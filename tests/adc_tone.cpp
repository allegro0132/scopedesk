#include "adc_table.hpp"
#include "../Driver/Tomic/TomicTone.hpp"
#include <cmath>
#include <memory>
#include <utility>

namespace tone=topaz::tone;
using Step=std::pair<uint32_t,uint64_t>;
using Steps=std::vector<Step>;
constexpr uint64_t token=uint64_t(PXIeToneTag)<<32|1;

struct Bus:RecordBus {
    Steps steps;
    unsigned serial=0,inject=0,registerFault=0,miss=0,words=0,phase=0,source=0x80;
    unsigned waitsCount=0,skipped=0,stop=0,drop=0,removed=0,hi=0,lo=0;
    bool natural=false,failed=false,badRelease=false,loseRelease=false;
    unsigned extra=0,slow=0;
    std::vector<unsigned> blocks;
    Bus() {
        reg(0x2024c)=2;
        reg(0x2160)=1;reg(0x2260)=2;
        reg(0x201f8)=0xc03;reg(0x24800)=reg(0x26800)=stampOff;
    }
    void ConfigurationWrite16(unsigned addr,uint16_t v) {
        assert(addr==4 && (v==0 || v==2));
        if (!v && badRelease) return;
        LinkBus::ConfigurationWrite16(addr,v);
    }
    void delayUS(unsigned t) {
        assert(cmd==2 && t>0 && !failed);
        steps.emplace_back(0,t);
        ++waitsCount;
        time+=t-(waitsCount==skipped);
        if (waitsCount==stop) available=0;
    }
    void MemoryRead32(unsigned b,unsigned a,uint32_t *v) {
        assert(available && cmd==2 && !failed);
        LinkBus::MemoryRead32(b,a,v);
        if (a==0x20e58 && ++serial==inject) reg(a)=*v=0;
        if (a==0 && extra && phase>=6 && phase<extra+6 && !((phase-6)%8) && blocks.size()==(phase-6)/8)
            blocks.push_back(io);
        if (a==0x20170) {
            assert(words<96 && phase && phase<=8+extra && (reg(0x20168)&2));
            assert(source==((phase>=3 && phase<=6+extra)?0xe0:0xa0));
            const auto offset=words%4;
            // Physical cores 0..3 live in columns 2,1,3,0. The first
            // pair visits the reference first. In the second pair it is last.
            const double periods[4]={-1.,1.,0.,0.};
            const double angle=(words/4+periods[offset]*.5)*2*3.14159265358979323846*193.7e6/1.25e9+phase*1.02;
            const int value=source==0xe0 ? int(300*std::sin(angle))-22:-360+int(offset);
            *v=uint32_t(value)&1023;
            ++words;
        }
        if (io==drop) { *v=UINT32_MAX;failed=true; }
        if (io==removed) available=0;
    }
    void MemoryWrite32(unsigned b,unsigned a,unsigned v) {
        assert(b==7 && available && cmd==2 && !failed && ++writes<=112+5*extra);
        if (a==0x2024c) {
            steps.emplace_back(a,v);
            if (++events!=registerFault) reg(a)=v;
        } else if (a==0x20e60) hi=v;
        else if (a==0x20e5c) lo=v;
        else if (a==0x20e54) {
            const bool relay=v==0xf422410 || v==0xf462410;
            assert(relay || v==0x2520701 || v==0x25e0701 || v==0x65a1701 || v==0x60e1701);
            if (v==0x2520701) source=lo;
            steps.emplace_back(v,lo|(relay?uint64_t(hi)<<32:0));
        } else if (a==0x2016c) {
            assert(v==(reg(a)?0u:0x2000301u));
            reg(a)=v;
        } else {
            assert(a==0x20168 && reg(0x2016c)==0x2000301);
            if (v==2) {
                assert(reg(a)==0x60202004 && ++phase<=8+extra);
                reg(a)|=natural ? 3:1;
                words=0;
            } else if (v==4) {
                if (phase!=miss) reg(a)|=2;
            } else {
                assert(v==1);
                reg(a)=0x60202004;
                if (loseRelease && phase==miss) drop=io+1;
                if (phase==slow) time+=700000;
            }
        }
    }
    unsigned events=0;
    tone::Report test(const AnalogCal &cal,bool expected=false,tone::Burst *burst=nullptr) {
        tone::Report r{};
        r.token=token;r.ordinal=5;
        if (burst) {
            r.burst=burst;
            extra=tone::extraFrames;
            r.token=(uint64_t(PXIeACBurstTag)<<32)|2;
        }
        tone::Probe<Bus,Bus> p(this,7,*this,r,&available);
        p.run(&cal);
        if (expected && !r.ok()) std::fprintf(stderr,"error %u stage %u addr %x value %x flags %x writes %u delay %u commands %u latch %x\n",
            unsigned(r.control.error),r.stage,r.control.errorAt,r.control.errorValue,r.control.flags,r.control.writes,
            r.delay,r.commands,r.latchLog);
        assert(r.ok()==expected && (badRelease || !cmd) && !startedOnce);
        const auto traffic=io+writes;
        p.run(&cal);
        assert(io+writes==traffic);
        return r;
    }
};

static void burstTests(const AnalogCal &cal,const Steps &control) {
    using namespace tone;
    constexpr uint64_t tag=uint64_t(PXIeACBurstTag)<<32|2;
    static_assert(extend(tag,1,1) && !extend(tag,2,2) && !extend(tag,1,0) &&
                  !extend(tag^1,1,1) && !extend(tag^(1ull<<35),1,1) &&
                  !extend(tag-1,0,0) && !extend(0,UINT32_MAX,UINT32_MAX));
    auto storage=std::make_unique<Burst>();
    Bus b;
    auto r=b.test(cal,true,storage.get());
    assert(b.phase==8+extraFrames && b.events==2 && b.source==0x80 && b.steps==control &&
           b.writes==112+extraFrames*5 && b.blocks.size()==pages && !b.cmd);
    uint64_t reply[PXIeACBurstWords]{};
    assert(!r.encode(reply,456) && !r.encode(reply,0,PXIeACBurstWords) &&
           r.encode(reply,456,PXIeACBurstWords) && reply[2]==tag);
    auto &x=*storage;
    assert(!x.page(456,tag,1,reply) && !x.seal(0,tag,1,r.normal) && !x.seal(456,tag-1,1,r.normal));
    assert(x.seal(456,tag,r.data.rows[5].atUS,r.normal) && !x.seal(456,tag,1,r.normal));
    for (unsigned j=1;j<=pages;++j) {
        assert(!x.page(456,tag^1,j,reply) && !x.page(457,tag,j,reply) && !x.page(456,tag,j,nullptr) &&
               !x.page(456,tag,j-1,reply) && !x.page(456,tag,j+1,reply) &&
               !x.page(456,tag,uint64_t(j)|(1ull<<33),reply));
        assert(x.page(456,tag,j,reply)==&x.blocks[j-1] && reply[3]==topaz::dma::pair(j,pages));
        ++x.nextPage;
        auto &z=x.blocks[j-1].rows[j%count];
        for (uint32_t *p:{&z.atUS,&z.armed,&z.done,&z.writes}) {
            const auto saved=*p;
            *p=UINT32_MAX;assert(!r.ok());*p=saved;
        }
        assert(r.ok());
    }
    assert(!x.page(456,tag,pages+1,reply));
    unsigned failures=0;
    for (auto n:{7u,74u,519u,6+extraFrames}) {
        Bus fail;fail.miss=n;
        auto d=std::make_unique<Burst>();
        auto out=fail.test(cal,false,d.get());
        assert(!out.ok() && fail.phase==n && fail.source==0x80 && !fail.cmd && !d->attachment);
        ++failures;
    }
    for (unsigned j=0;j<pages;++j) {
        // Each guard register, the FIFO start and a payload read are all
        // interrupted on different pages. A missing read is terminal.
        for (unsigned k=0;k<2;++k) {
            Bus f;
            auto d=std::make_unique<Burst>();
            unsigned at=b.blocks[j]+(j%2 ? (j/2)%16:32+j/2%64);
            (k ? f.drop:f.removed)=at;
            const auto out=f.test(cal,false,d.get());
            assert(!out.ok() && !f.cmd && !d->attachment && f.io==at);
            ++failures;
        }
    }
    Bus late;
    late.slow=501;
    auto d=std::make_unique<Burst>();
    auto delayed=late.test(cal,false,d.get());
    assert(!delayed.ok() && late.phase==501 && !late.cmd && late.source==0x80 && !d->attachment);
    Bus natural;
    natural.natural=true;
    d=std::make_unique<Burst>();
    assert(natural.test(cal,true,d.get()).ok() && d->writes==extraFrames*4 && natural.steps==control);
    std::printf("Internal FIFO burst: %u shots, %u pages, %u reads, %u writes, %u interrupted, deadline and replay checks passed\n",
                extraFrames,pages,b.io,b.writes,failures);
}

int main(int argc,char **argv) {
    static_assert(tone::next(token,0) && !tone::next(token,1) && !tone::next(token^1,0) &&
                  !tone::next(token^(1ull<<46),0) && !tone::next(0,UINT32_MAX));
    PXIeTomicKeys k{};
    PXIeTomicRelay relay{};
    assert(pxieTomicKeys(0,50,0,0,631,1,&k)!=PXIeTomicOK);
    assert(!pxieTomicRelay({50,0,0,631,.275},&relay));
    const auto good=adc_fixture::withInternalTone(adc_fixture::fixture());
    Bus b;
    auto r=b.test(good,true);
    assert(b.phase==8 && b.source==0x80 && b.events==2 && r.fifoWrites==40);
    if (argc==2 && !std::strcmp(argv[1],"--fixture")) {
        auto t=good;
        t.elapsed=7011;
        uint64_t v[PXIeToneWords]{};
        auto write=[](const auto &x) {assert(std::fwrite(&x,1,sizeof x,stdout)==sizeof x);};
        t.encode(v,456);write(v);write(t.image);
        r.encode(v,456);write(v);write(r.data);
        return 0;
    }
    if (argc==2 && !std::strcmp(argv[1],"--wire")) {
        for (auto &[a,v]:b.steps) std::printf("%u %llu\n",a,(unsigned long long)v);
        return 0;
    }
    const bool longRun=argc==2 && !std::strcmp(argv[1],"--burst");
    assert(argc==1 || longRun);
    if (longRun) {
        auto data=std::make_unique<tone::Burst>();
        Bus extended;
        const auto e=extended.test(good,true,data.get());
        uint64_t v[PXIeACBurstWords]{};
        assert(e.encode(v,456,PXIeACBurstWords));
        auto write=[](const auto &x) {assert(std::fwrite(&x,1,sizeof x,stdout)==sizeof x);};
        write(v);write(e.data);
        assert(data->seal(456,e.token,e.data.rows[5].atUS,e.normal));
        for (unsigned i=1;i<=tone::pages;++i) {
            uint64_t page[PXIeACPageWords]{};
            auto d=data->page(456,e.token,i,page);
            assert(d);write(page);write(*d);++data->nextPage;
        }
        return 0;
    }
    burstTests(good,b.steps);
    Bus other;other.natural=true;other.reg(0x2024c)=0;
    assert(other.test(good,true).fifoWrites==32);
    std::printf("FIFO tone qualification, %u reads, %u writes, %u serial polls, %u waits\n",
                b.io,b.writes,b.serial,b.waitsCount);
    // A fresh request with no valid calibration or an active panel output
    // must never reach the event latch or front end.
    for (unsigned i=0;i<2;++i) {
        const unsigned at=4*((26+3*i)*16+4);
        for (unsigned key:{388+4*(38*i+4),8256+at,10176+at,12096+at,700+12*i}) {
            auto bad=good;
            bad.image[key]^=1;
            {Bus x;x.test(bad);assert(!x.io && !x.writes);}
            std::memset(bad.image+key,255,4);
            adc_fixture::toneSum(bad);
            {Bus x;x.test(bad);assert(!x.io && !x.writes);}
        }
        {Bus x;x.reg(0x20a30+4*i)=0x101;x.test(good);assert(!x.writes);}
    }
    {Bus x;x.reg(0x20168)=1;x.test(good);assert(!x.writes);}
    {Bus x;x.reg(0x2058)=1;x.test(good);assert(!x.writes);}
    {Bus x;x.reg(0x2016c)=1;x.test(good);assert(!x.writes);}
    {Bus x;x.badRelease=true;x.test(good);assert(x.cmd==2);}
    for (unsigned i=1;i<=2;++i) {
        Bus x;x.registerFault=i;x.test(good);
    }
    for (unsigned i=1;i<=8;++i) {
        Bus x;x.miss=i;
        auto s=x.test(good);
        assert(s.filled==i-1 && s.healthy && s.returned && x.source==0x80 && x.reg(0x2024c)==2);
    }
    {
        Bus x;x.miss=4;x.loseRelease=true;
        auto s=x.test(good);
        assert(!s.returned && !s.healthy && x.failed && x.cmd==0);
    }
    for (unsigned i=1;i<=b.serial;++i) {
        Bus x;x.inject=i;
        auto s=x.test(good);
        assert(!s.returned && x.reg(0x2024c)==2);
    }
    for (unsigned i=1;i<=b.waitsCount;++i) {
        {Bus x;x.skipped=i;x.test(good);}
        {Bus x;x.stop=i;x.test(good);}
    }
    for (unsigned i=1;i<=b.io;++i) {
        {Bus x;x.drop=i;x.test(good);assert(x.io==i);}
        {Bus x;x.removed=i;x.test(good);assert(x.io==i);}
    }
    for (unsigned i=0;i<8;++i) {
        auto damaged=r;
        damaged.data.rows[i].done=0;assert(!damaged.ok());
        damaged=r;damaged.data.rows[i].armed=2;assert(!damaged.ok());
    }
    std::printf("Fault paths, %u missing reads, %u removals, %u serial, %u waits, 8 FIFO and guarded setup passed\n",
                b.io,b.io,b.serial,2*b.waitsCount);
}
