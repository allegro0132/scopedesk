#include "edge_bus.hpp"
#include "../Driver/Tomic/TomicComparatorStart.hpp"
namespace start=topaz::analog::comparator;

struct ComparatorBus:InputBus {
    unsigned issue=0,chosen=0,polled=0,guard=0;
    bool hit=true,echo=false;
    unsigned before=2,active=0x46,after=0x3c076;
    std::vector<unsigned> commandsStart;
    ComparatorBus(unsigned key,bool move):InputBus(false),hit(move) {
        PXIeTomicEdgeChoice x{};
        assert(pxieTomicEdgeChoice(key,&x));
        channel=x.input;rising=x.rising;
        ringMode=true;
    }
    void delayUS(unsigned us) {
        InputBus::delayUS(us);
        if (issue==23 && arm && us==2000) time+=120000;
    }
    void MemoryRead32(unsigned b,unsigned a,uint32_t *v) {
        InputBus::MemoryRead32(b,a,v);
        if (gone || *v==UINT32_MAX) return;
        if (a==start::input) {
            if (!echo) *v=chosen==0?before:chosen==2?active:after;
            if (issue==1+chosen/2) *v=0x10230;
            if (arm && chosen==2 && polled) {
                if (!echo && steps==2 && (*v==0x46 || *v==0x47)) *v^=1;
                if (issue==25+polled) *v=0x30149;
            }
        }
        if (a==0x20a30) {
            if (issue==4+guard) *v=1;
            ++guard;
        }
        if (a==0x20a34 && issue==11) *v=1;
        if (a==0x201a0 && arm) {
            *v=steps==2 && hit ?5:2;
            if ((issue==12 && !steps) || (issue==13 && steps==1)) *v=5;
            if (issue==14 && steps==2) *v=3;
            if (issue==15 && polled==7) *v=2;
            ++polled;
        }
        if (a==0x2109c && armed) {
            *v=hit && steps==2?96000+8192*polled:0;
            if (issue==16 && steps==1) *v=64;
            if (issue==17 && steps==2) *v=0;
            if (issue==18 && steps==2) *v|=2;
            if (issue==19 && steps==2) *v=128;
            if (issue==20 && !arm && latches==12) *v+=8;
        }
        if (a==0x210a4 && armed) *v=issue==21 && steps==2;
        if (a==0x201f8 && issue==22 && polled==8) *v=0;
        if (a==0x201f8 && issue==25 && polled==1) *v=0xc01;
        if (a==0x20e00 && issue==24 && armed && !arm) *v=0x11df;
    }
    void MemoryWrite32(unsigned b,unsigned a,uint32_t v) {
        assert(cmd==2 && !gone && a!=0x20a10 && a!=0x20a30 && a!=0x20a34 && a!=0x20b1c);
        if (a==start::input) {
            assert(!arm);
            commandsStart.push_back(v);
            if (select==4) {
                assert(v==0x20000 || v==0x20148 || v==0x20048 || v==0x4000);
                ++chosen;
                reg(a)=v;
                return;
            }
        }
        if (a==trig::rx && v==0x18000) {RecordBus::MemoryWrite32(b,a,v);return;}
        InputBus::MemoryWrite32(b,a,v);
    }
};

int main(int argc,char **argv) {
    auto cal=tableFixture();
    // Optional numeric rows from an already checked archive. The metadata,
    // DMA state, IDs and all controller observations remain test fixtures.
    if (argc==3) {
        assert(!strcmp(argv[2],"--numeric"));
        assert(fread(cal.image,1,sizeof cal.image,stdin)==sizeof cal.image && fgetc(stdin)==EOF);
        for (const auto &a:topaz::calibration::sections) {
            uint16_t sum=0;
            for (auto i=a.begin;i<a.end;++i) sum+=cal.image[i];
            cal.image[a.checksum]=uint8_t(sum);
            cal.image[a.checksum+1]=uint8_t(sum>>8);
        }
        cal.uniform=cal.matched=0;
        cal.check();
        assert(cal.ok());
    } else assert(argc==1 || argc==2);
    AnalogBus prep;
    analog::Sweep sweep;
    analog::Qualify<AnalogBus,AnalogBus>(&prep,7,prep,sweep,&prep.available).run(&cal);
    assert(sweep.ok());
    std::ofstream file;
    if (argc>=2) {
        file.open(argv[1],std::ios::binary);
        uint64_t header[16]{};
        cal.elapsed=7011;
        cal.encode(header,0x1c8);
        file.write(reinterpret_cast<char *>(header),sizeof header);
        file.write(reinterpret_cast<char *>(cal.image),sizeof cal.image);
    }
    unsigned passed=0,failed=0;
    auto trial=[&](ComparatorBus &b,uint64_t key,bool good,const AnalogCal *table) {
        start::Report q;
        start::Trial<ComparatorBus,ComparatorBus> d(&b,7,b,q,&b.available);
        d.run(table,&sweep,key);
        const auto &r=q.edge.control;
        if (q.valid()!=good) fprintf(stderr,"key %llu fault %u lost %u blocked %u expected %d\n",(unsigned long long)key,b.fault,b.lostAt,b.blocked,good);
        if (q.valid()!=good) fprintf(stderr,"issue %u step %u stage %u count %u error %u flags %x @%x %x writes %u serial %u commands %u waited %u elapsed %u us ready %u reads %u\n",
           b.issue,b.steps,q.edge.stage,q.edge.taken,unsigned(r.error),r.flags,r.errorAt,r.errorValue,
           r.writes,q.edge.serialWrites,q.edge.commands,q.edge.waitUS,r.elapsed,r.readyPolls,r.reads);
        assert(q.valid()==good && r.attempted && r.finished && !b.cmd && !b.pulses && b.armed<=1);
        const unsigned reads=b.access;
        d.run(table,&sweep,key);
        uint64_t wire[48]{},first[16]{};
        assert(b.access==reads && !start::permits(&q,PXIeComparatorBegin));
        assert(!q.page(PXIeComparatorStop+1,1,wire) && !q.page(PXIeComparatorBegin,0,wire) &&
               !q.page(PXIeComparatorTimes,1,nullptr));
        const uint64_t id=b.channel?0x1c9:0x1c8;
        assert(q.page(PXIeComparatorBegin,id,first)==good);
        if (!good) {
            assert(r.error!=rec::Error::none);
            ++failed;return;
        }
        ++passed;
        assert(b.guard==7 && b.armed==1 && b.steps==2 && b.polled==9 && b.thresholdCount==4 &&
               b.sourceCommands==5 && b.reg(trig::rx)==0x4000 && b.reg(0x20e00)==0x10df && !b.reg(trig::mux));
        assert(q.moved()==b.hit && (b.commandsStart==std::vector<unsigned>{0x4000,0x20000,0x20148,0x20048,0x4000}));
        // NI skips unchanged bias and VCAP writes on either input.
        unsigned firstThreshold=11;
        for (unsigned i=0;i<2;++i)
            firstThreshold+=(q.edge.profile.bias[i][analog::center]!=analog::mid)+(q.edge.profile.cap[i]!=0);
        assert(firstThreshold+1<b.serial.size());
        const auto hi=b.serial[firstThreshold],lo=b.serial[firstThreshold+1];
        assert(hi.first==0x06561701 && lo.first==hi.first &&
               hi.second==0x180000+(q.edge.profile.high[b.channel]<<4) &&
               lo.second==0x190000+(q.edge.profile.low[b.channel]<<4));
        q.published=true;
        for (unsigned i=0;i<3;++i) {
            assert(start::permits(&q,PXIeComparatorQuery+i));
            assert(q.page(PXIeComparatorQuery+i,id,wire+i*16));
        }
        assert(!start::permits(&q,PXIeInputBegin) && !start::permits(&q,PXIeFullBegin) &&
               start::permits(&q,PXIeTopazRecheck) && start::permits(&q,PXIeAnalogPage));
        assert(!memcmp(first,wire,sizeof first));
        for (unsigned i=0;i<9;++i) {
            const auto sample=q.samples[i];
            assert(sample==(b.echo ? 0x20148u : b.active^(i>=6 ? 1u:0u)));
            const auto low=uint32_t(wire[25+i]);
            assert(low>>24==0xa0+i && ((low>>4)&0xfffff)==sample && (low&15)==(i>=6 && b.hit?5u:2u));
            auto altered=q;
            altered.samples[i]^=4;
            assert(!altered.valid() && !altered.page(PXIeComparatorTimes,id,first));
        }
        if (argc>=2) file.write(reinterpret_cast<char *>(wire),sizeof wire);
    };
    for (unsigned key=1;key<=68;++key) for (bool released:{true,false}) for (bool echo:{false,true}) {
        ComparatorBus b(key,released);b.echo=echo;
        trial(b,key,true,&cal);
    }
    assert(!start::observed(2,0x47,true));
    assert(!start::localSelected(2,0x148) && start::localSelected(2,0x10148));
    assert(start::standaloneSelected(2,0x20148) && !start::standaloneSelected(2,0x10148));
    assert(start::sampling(0x46,0x47) && start::sampling(0x3c077,0x3c076) &&
           !start::sampling(0x20148,0x20149) && !start::sampling(0x46,3));
    for (unsigned key:{33u,36u}) {
        for (bool moved:{false,true}) for (auto after:{0x3c076u,0x3c077u}) {
            ComparatorBus probe(key,moved);
            probe.active=0x47; probe.after=after;
            trial(probe,key,true,&cal);
        }
        for (unsigned first:{0u,0x4000u}) {
            ComparatorBus broken(key,true);
            broken.before=first; broken.active=0x47;
            trial(broken,key,false,&cal);
            assert(!broken.armed);
        }
        for (auto selected:{0x45u,0x48u,0x147u,0x10147u,0x1047u,0x3c047u,0x10148u,0x148u}) {
            ComparatorBus broken(key,true);
            broken.active=selected;
            trial(broken,key,false,&cal);
            assert(!broken.armed);
        }
        for (auto after:{0u,2u,0x47u,0x4000u,0x3c075u}) {
            ComparatorBus broken(key,true);
            broken.active=0x47; broken.after=after;
            trial(broken,key,false,&cal);
        }
        ComparatorBus b(key,true);
        for (unsigned i=1;i<=34;++i) {
            ComparatorBus broken(key,true);
            broken.issue=i;
            trial(broken,key,false,&cal);
        }
        for (unsigned i:{1u,3u,7u,11u,12u}) {
            ComparatorBus broken(key,true);
            broken.fault=i;
            trial(broken,key,false,&cal);
        }
        trial(b,key,true,&cal);
        for (unsigned i=1;i<=b.access;++i) {
            ComparatorBus broken(key,true);
            broken.lostAt=i;
            trial(broken,key,false,&cal);
        }
        for (unsigned i=1;i<=b.ready;++i) {
            ComparatorBus broken(key,true);
            broken.blocked=i;
            trial(broken,key,false,&cal);
        }
    }
    for (uint64_t key:{0ull,69ull,0x100000021ull,~0ull}) {
        ComparatorBus b(33,true);trial(b,key,false,&cal);
        assert(!b.access);
    }
    ComparatorBus b(33,true);
    trial(b,33,false,nullptr);
    auto bad=cal;
    bad.image[692]^=1;
    trial(b,33,false,&bad);
    assert(!b.access);
    if (argc>=2) assert(file.good());
    printf("Analog start: %u validated trials, %u faults, no backplane output, no bus master\n",passed,failed);
}
