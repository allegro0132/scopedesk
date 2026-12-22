#include "stream_bus.hpp"
#include "selector_echo.hpp"
#include "../Driver/Trigger/PairedStart.hpp"
#include <cstring>
#include <memory>

namespace launch=topaz::launch;
constexpr uint64_t origin=1000000;
struct LaunchBus:Controller {
    PXIeBarrier gates[5]{};
    const bool source;
    selector_test::Injection inject;
    unsigned issue=0,driveWrites=0,startsSent=0,selectWrites=0,observations=0;
    uint64_t edge=0;
    bool echo=false,terminal=false,ordinary=false;
    unsigned selectionReads=0;
    explicit LaunchBus(bool a):source(a) {
        ringMode=true;
        streamPeriodNS=5000;
        time=origin;
        reg(0x201f8)=0xc03;
    }
    void ConfigurationWrite16(unsigned addr,uint16_t value) {
        assert(value==0 || value==2);
        Controller::ConfigurationWrite16(addr,value);
    }
    void delayUS(unsigned us) {
        assert(cmd==2);
        time+=us;
        if (issue==18 && us==500) time--;
        if (issue==19 && us==250) time+=30000;
        if (us!=100) return;
        for (unsigned i=0;i<5;i++) {
            auto &g=gates[i];
            if (!PXIeWaiting(&g) || PXIeReleased(&g)) continue;
            constexpr uint32_t schedules[2][5]={{4000,7100,15400,0,0},{2000,6200,7000,14000,15400}};
            assert(schedules[source][i]>0);
            if (time<origin+schedules[source][i]) return;
            if (issue==21+i) return;
            if (issue==31+i) {PXIeCancel(&g);return;}
            if (issue==41+i) {g.released=g.waiting+1;return;}
            if (issue==51+i) {g.waiting+=7;return;}
            if (issue==61+i) {gates[4].released=UINT64_MAX;return;}
            if (!source && i==1) edge=origin+6300;
            assert(PXIeAnswer(&g,g.waiting));
            return;
        }
    }
    void MemoryRead32(unsigned b,unsigned a,uint32_t *v) {
        Controller::MemoryRead32(b,a,v);
        if (*v==UINT32_MAX) return;
        if (a==launch::input && !echo) {
            *v=selectWrites==0 ? (select==4 ? 0x3c076u:2u):selectWrites<(source?6u:3u)?3u:0x3c076u;
        }
        if (a==launch::input && selectWrites==(source?3u:2u) && !armed) {
            ++selectionReads;
            if (!echo && !ordinary) *v=source?0x2003u:0x3c077u;
            if (issue==82 && selectionReads==2) *v=3;
            if (issue==83) *v=source?0x2002u:0x2003u;
            if (issue==84) *v=0x2003u;
        }
        if (issue==84 && a==launch::input && !selectWrites && select==4) *v=0x4000;
        if (a==launch::input && ((issue==1 && !selectWrites) || (issue==2 && selectWrites==2) ||
            (issue==2 && selectWrites==3) || (issue==3 && !arm && armed))) *v=0xbad;
        if (a==launch::input && !selectWrites) {
            if (!select && (issue==77 || issue==81)) *v=issue==77?0x3c076:0;
            if (select==4 && issue==78) *v=0x3c077;
            if (select==4 && issue==79) *v=3;
        }
        if (a==launch::line) {
            if (!echo) *v=0;
            if (issue==4 && !selectWrites) *v=32;
            if (issue==5 && !armed && selectWrites>0) *v=0x2322;
            if (issue==6 && armed && arm) *v=0x2322;
            if (issue==7 && !arm && armed) *v=0x120;
            if (issue==76 && driveWrites==3) *v=0x120;
            inject.read(v);
        }
        if (a==launch::pfi0 && issue==8) *v=0x100;
        if (a==launch::pfi1 && issue==9 && armed) *v=0x130;
        if (arm && a==0x201a0) {
            *v=!edge?2:time-edge<5120?3:5;
            if (issue==10 && !edge) *v=3;
            if (issue==11 && edge) *v=2;
            if (issue==12 && edge) {*v=10;terminal=true;}
            if (issue==13 && observations>0) *v=3;
            if (edge && *v==5) ++observations;
        }
        if (a==0x2109c && arm && issue==14 && !edge) *v=8;
        if (a==0x210a4 && arm && issue==15 && edge) *v=1;
        if (a==0x2109c && arm && issue==16 && edge) *v=64;
        if (a==0x201f8 && arm && issue==17) *v=0xd03;
        if (a==0x2109c && !arm && armed && issue==20) *v=64;
    }
    void MemoryWrite32(unsigned b,unsigned a,uint32_t value) {
        assert(cmd==2 && b==7 && a!=launch::pfi0 && a!=launch::pfi1 &&
               a!=0x26800 && a!=0x24800 && (a<0x2000 || a>=0x3000));
        assert(!terminal || a!=0x20184 || value!=8);
        if (a==launch::line) {
            assert(source && driveWrites<3);
            const unsigned expected[]={0x120,0x20,0};
            assert(expected[driveWrites++]==value);
            if (value==0x120) assert(!armed && reg(launch::input)==0x458100);
            reg(a)=value; ++writes; return;
        }
        if (a==launch::input && select==4) {
            if (!source) assert(value!=0x454100 && value!=0x458100);
            if (value==0x454100) {
                assert(arm && source && !startsSent && driveWrites==1 && !latched);
                ++startsSent;
                edge=time;
            }
            ++selectWrites;
            reg(a)=value; ++writes;return;
        }
        Controller::MemoryWrite32(b,a,value);
        if (a==0x21098 && value==1 && armed) {
            reg(0x210a4)=0;
            reg(0x2109c)=!edge ? 0:arm ? uint32_t(64+((time-edge)*8/5&~63ull)):32768;
        }
    }
};

static unsigned count=0;
template<bool Source> unsigned run(unsigned issue=0,unsigned unplug=0,FILE *out=nullptr,bool echo=false,bool ordinary=false,
                                  selector_test::Injection inject={}) {
    ++count;
    const uint64_t id=Source?456:457;
    auto bus=std::make_unique<LaunchBus>(Source);
    auto &b=*bus;
    b.inject=inject;
    b.issue=issue;b.echo=echo;b.gone=unplug;b.ordinary=ordinary;
    if (issue==71) b.gates[0].waiting=12;
    if (issue==72) b.gates[1].released=1;
    if (issue==73) b.cmd=2;
    launch::Report report;
    launch::Trial<LaunchBus,LaunchBus,Source> trial(&b,7,b,&b.available,report,issue==74?nullptr:b.gates);
    uint64_t pages[48]{},saved[16]{};
    assert(!report.page(PXIeLaunchBegin,id,pages));
    trial.run(issue!=75);
    const auto n=b.io+b.writes;
    trial.run(true);
    assert(n==b.io+b.writes && (issue==73 || !b.cmd));
    assert(b.armed<=1 && !b.pulses && b.startsSent<=unsigned(Source));
    assert(!b.installed && !b.startedOnce && (Source || !b.driveWrites));
    if (!unplug) assert(!b.driveWrites || (b.driveWrites==3 && !b.reg(launch::line)));
    assert(!launch::permits(&report,PXIeLaunchBegin) && launch::permits(&report,PXIeTopazQuery) &&
           !launch::permits(&report,PXIeTickStart) && !launch::permits(&report,PXIeRingDuoTwenty));
    if (issue>=77 && issue<=81) assert(!b.armed && !b.driveWrites && !b.selectWrites);
    if (issue>=82 && issue<=84) {
        assert(!b.armed && !b.driveWrites && !b.startsSent && report.stage==2);
        assert(b.selectionReads==(issue==82?2u:1u));
    }
    if (inject.at) {
        assert(b.inject.hit && !b.armed && !b.startsSent && !b.pulses);
        assert(b.driveWrites==(Source && inject.at==3 ? 3u:0u));
    }
    if (issue || unplug || inject.at) {
        if (report.passed()) std::fprintf(stderr,"unhandled issue %u/%u source=%u\n",issue,unplug,Source);
        assert(!report.passed() && report.control.error!=rec::Error::none && !report.page(PXIeLaunchQuery,id,pages));
        return b.io;
    }
    const auto &r=report.control;
    if (!report.passed()) std::fprintf(stderr,"bad: source %u stage %u error %u where %x value %x "
        "flags %x expected %x g%u q%u m%u r%u first%u raw%llu e%llu..%llu\n",
        Source,report.stage,unsigned(r.error),r.errorAt,r.errorValue,r.flags,topaz::live::required,
        report.start.confirmed,report.start.quiet,report.start.samples,report.start.activePolls,report.start.first,
        (unsigned long long)r.raw,(unsigned long long)report.start.begin,(unsigned long long)report.start.end);
    assert(report.passed() && b.armed==1 && b.startsSent==unsigned(Source) && b.driveWrites==(Source?3:0));
    if (!echo) assert(report.start.before==2 && report.afterSetup==0x3c076);
    assert(b.selectionReads==2 && report.start.trialEcho==report.start.selected);
    if (!echo) assert(report.start.trialEcho==(ordinary?3u:Source?0x2003u:0x3c077u));
    auto corrupted=report;
    corrupted.start.trialEcho^=1;
    assert(!corrupted.passed());
    corrupted=report;
    corrupted.afterSetup=0x3c077;
    assert(!corrupted.passed());
    assert(!launch::permits(&report,PXIeLaunchQuery));
    report.published=true;
    assert(launch::permits(&report,PXIeTopazRecheck) && launch::permits(&report,PXIeCalibrationQuery));
    for (unsigned j=0;j<3;++j) {
        assert(report.page(PXIeLaunchQuery+j,id,pages+16*j) && launch::permits(&report,PXIeLaunchQuery+j));
    }
    assert(report.page(PXIeLaunchBegin,id,saved) && !std::memcmp(saved,pages,sizeof saved));
    assert(!report.page(PXIeLaunchStop+1,id,saved) && !report.page(PXIeLaunchBegin,0,saved));
    assert(!report.page(PXIeLaunchBegin-1,id,saved) && !report.page(PXIeLaunchTimes,id,nullptr));
    if (out) assert(std::fwrite(pages,sizeof pages,1,out)==1);
    return b.io;
}
template<bool Source> void failures(unsigned reads) {
    for (unsigned i=1;i<=20;++i) run<Source>(i);
    for (unsigned n=0;n<(Source?5u:3u);++n) for (unsigned base:{21,31,41,51,61}) run<Source>(base+n);
    for (unsigned i=71;i<=75;++i) run<Source>(i);
    if (Source) run<Source>(76);
    for (unsigned n:{77,78,79,81,82,83,84}) run<Source>(n);
    // Before setup, after selection, and immediately before arming.
    for (auto value:selector_test::echoes) for (unsigned at=1;at<=3;++at)
        run<Source>(0,0,nullptr,false,false,{at,value});
    for (unsigned i=1;i<=reads;++i) run<Source>(0,i);
}
int main(int argc,char **argv) {
    for (unsigned cold:{0u,2u,0x4000u,0x3c076u,0x3c077u,0x47u}) {
        for (unsigned x=0;x<0x40000;++x) {
            const bool expected=(cold==0 || cold==2 || cold==0x4000) &&
                (x==cold || x==0x4000 || (cold==2 && x==0x3c076));
            assert(launch::setupStatus(cold,x)==expected);
            for (bool sender:{false,true}) {
                const bool observed=launch::observed(cold,x,sender,true);
                assert(launch::trialSelection(cold,0x3c076,x,sender)==
                       (cold==2 && (observed || (sender && x==0x2003))));
                assert(!launch::observed(cold,0x2003,sender,true));
            }
        }
    }
    assert(argc==1 || argc==2);
    auto file=argc==2?std::fopen(argv[1],"wbx"):nullptr;
    assert(argc==1 || file);
    auto a=run<true>(0,0,file);
    auto b=run<false>(0,0,file);
    run<true>(0,0,file,true);run<false>(0,0,file,true);
    if (file) assert(!std::fclose(file));
    run<true>(0,0,nullptr,false,true);
    run<false>(0,0,nullptr,false,true);
    failures<true>(a);
    failures<false>(b);
    std::printf("Paired start: %u trials, %u/%u lost reads, one source, no DMA\n",count,a,b);
}
