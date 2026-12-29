#pragma once
#include "analog_bus.hpp"
#include "../Driver/Tomic/TomicReadback.hpp"
#include <fstream>
#include <memory>
using namespace topaz::tomic;
namespace {
AnalogCal fixture(unsigned base=480) {
    auto cal=tableFixture();
    for (unsigned k=0;k<3;++k) for (unsigned i=0;i<4;++i) {
        uint32_t code=base+20*k+i;
        std::memcpy(&cal.image[18048+96*k+4*i],&code,4);
    }
    const auto &s=topaz::calibration::sections[5];
    uint16_t sum=0;
    for (unsigned i=s.begin;i<s.end;++i) sum+=cal.image[i];
    cal.expected[5]=cal.actual[5]=sum;
    return cal;
}

// Independent model. Writes update an external bank first. Current values
// change only when the selected core acknowledges the request.
struct Chip: AnalogBus {
    struct Lane {
        uint32_t offset=512,gain=513,phase=514,trimmer=7;
        uint32_t go=0,og=0,gg=0,pg=0,busy=0;
    } chip[4];
    uint32_t id=0x41c,control=0x184,selected=0,sendValue=0,query=0,reply=0,active=0;
    unsigned serialStep=0,queries=0,mutate=0,stuck=0,invalid=0,commands=0,ignored=0;
    unsigned delayed=0,slow=0,stall=0,mismatch=0;
    bool incremental=false,corruptAfter=false,reading=false,waiting=false;
    std::vector<std::pair<unsigned,unsigned>> trace;
    void delayUS(unsigned u) {
        assert(cmd==2 && u==500 && !waiting && !reading);
        ++delayed;
        time+=u-(faultSleep==delayed);
        if (offlineOnSleep==delayed) available=0;
    }
    uint32_t readout(unsigned reg) {
        ++queries;
        if (reg==0) return id;
        if (reg==1) return control;
        if (reg==15) return selected;
        if (!selected || selected>4) return 65535;
        auto &l=chip[selected-1];
        switch (reg) {
            case 17:
                if (l.busy) { --l.busy; return 1; }
                if (l.go) {
                    if (!corruptAfter) {
                        l.offset=l.og;
                        if (!incremental) {l.gain=l.gg; l.phase=l.pg;}
                    }
                }
                return 0;
            case 19:return l.trimmer;
            case 33:return l.offset;
            case 35:return l.gain;
            case 37:return l.phase;
            default:assert(false);return 0;
        }
    }
    void MemoryRead32(unsigned b,unsigned a,uint32_t *v) {
        AnalogBus::MemoryRead32(b,a,v);
        if (*v==UINT32_MAX) return;
        if (a==0x20e5c) {
            assert(reading && !waiting);
            *v=reply|0xa5000000;
            reading=false;
            if (invalid==queries) *v=65535;
            if (mismatch==queries) *v^=1;
            if (slow==queries) time+=10001;
        } else if (a==0x20e58 && stall && serialReads>=stall) *v=0;
    }
    void execute(unsigned w) {
        unsigned r=w>>16, v=w&65535;
        if (r==0x8f) { assert(v<=4); selected=v; return; }
        assert(selected && selected<=4);
        auto &l=chip[selected-1];
        if (incremental) assert(r==0xa0 || r==0x90);
        switch (r) {
            case 0x93: assert(v==7); l.trimmer=v; break;
            case 0xa0: assert(v<1024); l.og=v; break;
            case 0xa2: assert(v<1024); l.gg=v; break;
            case 0xa4: assert(v<1024); l.pg=v; break;
            case 0x90:
                assert(!l.go ? v==(incremental?0x08u:0xa8u) : !v);
                if (v) {
                    ++active;
                    assert(incremental || active==selected);
                    l.busy=stuck==active?200:active-1;
                } else assert(!l.busy);
                l.go=v;
                break;
            default:assert(false);
        }
    }
    void MemoryWrite32(unsigned b,unsigned a,uint32_t value) {
        assert(cmd==2 && b==7 && !dropped && !reading);
        assert(++writes<=TrimProof::writeLimit);
        trace.emplace_back(a,value);
        if (a==0x20e5c) {
            assert(!waiting && !serialStep);
            serialStep=1;
            sendValue=value;
            return;
        }
        assert(a==0x20e54);
        ++commands;
        if (value==0x02031710) {
            assert(waiting && !serialStep);
            waiting=false;
            reading=true;
            reply=readout(sendValue);
            return;
        }
        assert(!waiting && serialStep);
        serialStep=0;
        if (value==0x02020f10) waiting=true;
        else {
            assert(value==0x02021710);
            execute(sendValue);
        }
    }
};

TrimProof exercise(Chip &bus,const AnalogCal &cal,bool pass=false) {
    TrimProof p{};
    ApplyTrim<Chip,Chip> work(&bus,7,bus,p,&bus.available);
    work.run(&cal);
    if (p.ok()!=pass) fprintf(stderr,"unexpected stage=%u err=%u R/W=%u/%u readbacks=%u flags=%x mask=%x/%x offset=%x value=%x\n",
            p.stage,unsigned(p.control.error),p.control.reads,p.control.writes,p.readbacks,p.control.flags,
            p.control.afterMask,p.control.stoppedMask,p.control.errorAt,p.control.errorValue);
    assert(p.ok()==pass && p.control.finished && !bus.accessesAfterLost);
    assert(!pass ? p.control.error!=rec::Error::none : p.control.error==rec::Error::none);
    assert((bus.cmd==0 || bus.configFault==2) && !bus.startedOnce && !bus.prepared);
    const auto io=bus.access, sent=bus.commands, cfg=bus.cfg;
    work.run(&cal);
    assert(bus.access==io && bus.commands==sent && bus.cfg==cfg);
    return p;
}
} // namespace
