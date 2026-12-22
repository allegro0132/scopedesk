#include "band_fixture.hpp"
#include "../Driver/Tomic/TomicSense.hpp"
#include <cstdio>
#include <cstring>

namespace sense=analog::sense;
struct PassiveBus: InputBus {
    unsigned tamper=0, armedCommands=0;
    PassiveBus(unsigned mv,unsigned key):InputBus(false) {
        crossMode=true;
        PXIeSenseChoice c{};
        assert(pxieSenseChoice(key,mv,&c));
        spanMV=mv;
        channel=c.input;
        rising=c.rising;
    }
    void MemoryWrite32(unsigned b,unsigned a,uint32_t v) {
        if (arm && a==0x20e54) ++armedCommands;
        assert(a!=0x20e20 && a!=0x20a34 && a!=trig::tx && a!=0x24800 && a!=0x26800);
        InputBus::MemoryWrite32(b,a,v);
    }
    void MemoryRead32(unsigned b,unsigned a,uint32_t *v) {
        InputBus::MemoryRead32(b,a,v);
        if (gone) return;
        if (arm && a==0x201a0 && activePolls==3) {
            if (tamper==1) *v=10;
            if (tamper==2) *v=3;
            if (tamper==3) *v=6;
        }
        if (arm && latches==4) {
            if (a==0x2109c && tamper==4) *v=PXIeCrossStride;
            if (a==0x2109c && tamper==5) *v=1025;
            if (a==0x210a4 && tamper==6) *v=1;
            if (a==0x201f8 && tamper==7) *v|=0x100;
        }
        if (!arm && armed) {
            if (a==0x2109c && tamper==8) *v=0;
            if (a==0x210a4 && tamper==9) *v=1;
            if (a==0x2109c && tamper==10) *v=64;
            if (a==0x2109c && tamper==11) *v=PXIeCrossStride;
            if (a==0x2109c && tamper==12) *v=70001;
            if (a==0x201f8 && tamper==13) *v|=0x100;
        }
    }
};
using Check=sense::Check<PassiveBus,PassiveBus>;

static analog::Sweep sweep(const AnalogCal &cal,unsigned mv,unsigned band=20) {
    AnalogBus bus;
    bus.spanMV=mv;
    bus.bandMHz=band;
    analog::Sweep s;
    analog::Qualify<AnalogBus,AnalogBus>(&bus,7,bus,s,&bus.available).run(&cal,pxieTomicLivePreset(mv,band));
    assert(s.ok());
    return s;
}
static sense::Report run(PassiveBus &q,const AnalogCal *cal,const analog::Sweep *s,uint64_t key,bool pass) {
    sense::Report o;
    Check t(&q,7,q,o,&q.available);
    t.run(cal,s,key);
    const auto &e=o.edge;
    const auto &r=e.control;
    if (o.ok()!=pass) fprintf(stderr,"bad %u %u: err %u offset=%x stage %u flags %x writes %u commands %u waits %u polls %u access %u\n",
       q.fault,q.tamper,unsigned(r.error),r.errorAt,e.stage,r.flags,e.serialWrites,e.commands,e.waitUS,r.polls,q.access);
    assert(o.ok()==pass && r.finished && r.attempted && !q.cmd && !q.pulses && !q.armedCommands &&
           !q.steps && q.armed<=1 && q.captures<=1 && (r.error==rec::Error::none)==pass);
    const auto before=q.access;
    t.run(cal,s,key);
    assert(before==q.access);
    if (pass) {
        assert(e.returned && !q.arm && q.armed==1 && q.stopCommands==1 && q.thresholdCount==4 && q.sourceCommands==5);
        assert(q.selected==1 && q.adc==2 && q.reg(trig::rx)==0x4000 && !q.reg(trig::mux) && q.reg(0x20e00)==0x10df);
        for (const auto &cmd:q.serial) if (cmd.first==0x065a1701) {
            const unsigned i=(cmd.second>>16)&1;
            const unsigned dac=cmd.second & 65535;
            assert(dac==analog::mid || dac==e.profile.bias[i][analog::center]);
        }
    }
    return o;
}
// Verify an archived front-end sweep on the same simulated receiver.
// Driver and card here are test objects. The original archive is never
// modified or reused as a current version or a real measurement.
static void history() {
    auto cal=tableFixture();
    uint64_t words[16]{};
    assert(std::fread(words,1,sizeof words,stdin)==sizeof words);
    assert(std::fread(cal.image,1,sizeof cal.image,stdin)==sizeof cal.image);
    for (auto area:topaz::calibration::sections) {
        uint16_t sum=0;
        for (auto n=area.begin;n<area.end;++n) sum+=cal.image[n];
        cal.image[area.checksum]=uint8_t(sum);
        cal.image[area.checksum+1]=uint8_t(sum>>8);
    }
    cal.uniform=cal.matched=0;
    cal.check();
    assert(cal.ok());
    analog::Sweep s{};
    s.stage=6;
    s.returned=s.healthy=true;
    auto lo=[&](unsigned n) {return uint32_t(words[n]);};
    auto hi=[&](unsigned n) {return uint32_t(words[n]>>32);};
    assert(s.profile.resolve(cal,true,hi(5)>>16));
    const auto span=s.profile.rangeMV;
    s.serialWrites=lo(5);
    s.serialCommands=hi(5)&65535;
    s.fifoWrites=lo(6);
    s.words=hi(6);
    s.waitUS=lo(7);
    auto &r=s.control;
    r.elapsed=hi(7);
    r.readyPolls=lo(8);
    r.reads=hi(8);
    r.afterMask=lo(11);
    r.stoppedMask=hi(11);
    r.finished=true;
    r.flags=lo(10);
    r.writes=s.serialWrites+2;
    r.oldEvent=(hi(10)>>8)&255;
    r.event=(hi(10)>>16)&255;
    r.finalEvent=hi(10)>>24;
    for (auto &f:s.frame) {
        assert(std::fread(f.raw,1,sizeof f.raw,stdin)==sizeof f.raw);
        if (++s.filled==4) assert(s.response(0));
        if (s.filled==7) assert(s.response(1));
    }
    assert(std::getc(stdin)==EOF && !std::ferror(stdin) && s.ok());
    uint64_t same[16]{};
    s.encode(same,words[1]);
    for (unsigned i=1;i<16;++i) assert(same[i]==words[i]);
    for (unsigned k=1;k<=PXIeSenseChoices;++k) {
        PassiveBus b(span,k);
        auto o=run(b,&cal,&s,k,true);
        uint64_t meta[PXIeSenseWords]{};
        assert(o.encode(meta,words[1]));
        assert(std::fwrite(meta,1,sizeof meta,stdout)==sizeof meta);
    }
}

int main(int argc,char **argv) {
    if (argc==2 && std::strcmp(argv[1],"--history")==0) {history();return 0;}
    auto cal=withBands(tableFixture());
    std::ofstream output;
    assert(argc==1 || argc==2);
    if (argc==2) {
        output.open(argv[1],std::ios::binary);
        uint64_t meta[16]{};
        cal.elapsed=7011; // synthetic duration required by the host wire validator
        cal.encode(meta,0x1c8);
        output.write(reinterpret_cast<const char *>(meta),sizeof meta);
        output.write(reinterpret_cast<const char *>(cal.image),sizeof cal.image);
    }
    unsigned failures=0;
    for (unsigned band:{20u,175u,300u}) for (unsigned span:{50u,100u,200u,500u,1000u,2000u,5000u,10000u,20000u,50000u}) {
        auto s=sweep(cal,span,band);
        for (unsigned id=0;id<PXIeSenseGridCount;++id) {
            const auto k=pxieSenseGridKey(id);
            if (((k<=32 ? 20+10*((k-1)/8):20+(k-256)/8)*span)%200) {
                PXIeSenseChoice invalid{};
                assert(!pxieSenseChoice(k,span,&invalid));
                continue;
            }
            PassiveBus b(span,k);
            b.bandMHz=band;
            auto o=run(b,&cal,&s,k,true);
            uint64_t meta[PXIeSenseWords]{};
            assert(o.encode(meta,0x1c8) && !o.encode(meta,0) && !o.encode(nullptr,0x1c8));
            if (argc==2) output.write(reinterpret_cast<const char *>(meta),sizeof meta);
            if (k==1 && span==1000) {
                sense::Report bad{};
                for (unsigned sel=0;sel<0x60000;++sel) {
                    const bool query=sel==PXIeTopazQuery;
                    const bool read=sel==PXIeSenseQuery || sel==PXIeTopazRecheck ||
                        sel==PXIeTrimQuery || sel==PXIeAnalogQuery || sel==PXIeAnalogPage ||
                        sel==PXIeCalibrationQuery || (sel>=PXIeCalibrationFirst &&
                        sel<PXIeCalibrationFirst+PXIeCalibrationPages);
                    assert(sense::permits(&o,sel)==(query || read) &&
                           sense::permits(&bad,sel)==query && sense::permits(nullptr,sel));
                }
                assert(!bad.encode(meta,0x1c8));
            }
            for (unsigned j=0;j<sense::samples;++j) {
                auto bad=o;
                bad.edge.point[j].done=1;
                assert(!bad.ok());
                bad=o;
                bad.edge.point[j].us=~0u;
                assert(!bad.ok());
            }
        }
    }
    if (argc==2) {output.close();assert(output.good());}
    constexpr unsigned span=10000,key=9;
    auto s=sweep(cal,span);
    PassiveBus good(span,key);
    run(good,&cal,&s,key,true);
    for (unsigned f:{1,2,3,4,5,7,8,10,11,12,16}) {
        PassiveBus q(span,key);
        q.fault=f;
        run(q,&cal,&s,key,f==16);
        if (f!=16) ++failures;
    }
    for (unsigned t=1;t<=13;++t) {
        PassiveBus q(span,key);
        q.tamper=t;
        auto o=run(q,&cal,&s,key,t==8);
        if (t!=8) ++failures;
        assert(o.edge.returned);
    }
    for (unsigned i=1;i<=good.access;++i) {
        PassiveBus q(span,key);
        q.lostAt=i;
        run(q,&cal,&s,key,false);
        assert(q.gone && q.access==i);
        ++failures;
    }
    for (unsigned i=1;i<=good.ready;++i) {
        PassiveBus q(span,key);
        q.blocked=i;
        run(q,&cal,&s,key,false);
        ++failures;
    }
    for (unsigned i=0;i<7;++i) {
        PassiveBus q(span,key);
        auto stale=s;
        if (i==1) ++stale.profile.cap[0];
        if (i==2) stale.returned=false;
        if (i==3) q.available=0;
        run(q,i?&cal:nullptr,i==4?nullptr:&stale,i==5?0:i==6?uint64_t(1)<<32:key,false);
        assert(!q.access && !q.armed);
        ++failures;
    }
    printf("Passive receiver: 6168 centered settings, %u failures rejected, no DMA or pulse\n",failures);
}
