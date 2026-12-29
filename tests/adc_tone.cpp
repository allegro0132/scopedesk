#include "analog_bus.hpp"
#include "../Driver/Tomic/TomicTone.hpp"
#include <cmath>
#include <utility>

namespace tone=topaz::tone;
using Step=std::pair<uint32_t,uint64_t>;
using Steps=std::vector<Step>;
constexpr uint64_t token=uint64_t(PXIeToneTag)<<32|1;

static void sum(AnalogCal &cal) {
    for (auto section:{3u,5u}) {
        const auto &a=topaz::calibration::sections[section];
        uint16_t s=0;
        for (unsigned j=a.begin;j<a.end;++j) s+=cal.image[j];
        cal.actual[section]=cal.expected[section]=s;
    }
}
static AnalogCal internalTable() {
    auto t=tableFixture();
    auto word=[&](unsigned off,auto x) {
        static_assert(sizeof(x)==4);
        std::memcpy(&t.image[off],&x,4);
    };
    for (unsigned i=0;i<2;++i) {
        const unsigned at=4*((26+3*i)*16+4);
        word(388+4*(38*i+4),48000.f-200*i);
        word(8256+at,32780u+i*13);
        word(10176+at,.765625f+.001953125f*i);
        word(12096+at,.00048828125f);
        word(700+12*i,2562u+i*8);
    }
    sum(t);
    return t;
}

struct Bus:RecordBus {
    Steps steps;
    unsigned serial=0,inject=0,registerFault=0,miss=0,words=0,phase=0,source=0x80;
    unsigned waitsCount=0,skipped=0,stop=0,drop=0,removed=0,hi=0,lo=0;
    bool natural=false,failed=false,badRelease=false,loseRelease=false;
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
        if (a==0x20170) {
            assert(words<96 && phase && phase<=8 && (reg(0x20168)&2));
            assert(source==((phase>=3 && phase<=6)?0xe0:0xa0));
            const auto offset=words%4;
            const double angle=(words/4)*2*3.14159265358979323846*193.7e6/1.25e9+phase*1.02+offset*.46;
            const int value=source==0xe0 ? int(300*std::sin(angle))-22:-360+int(offset);
            *v=uint32_t(value)&1023;
            ++words;
        }
        if (io==drop) { *v=UINT32_MAX;failed=true; }
        if (io==removed) available=0;
    }
    void MemoryWrite32(unsigned b,unsigned a,unsigned v) {
        assert(b==7 && available && cmd==2 && !failed && ++writes<=112);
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
                assert(reg(a)==0x60202004 && ++phase<=8);
                reg(a)|=natural ? 3:1;
                words=0;
            } else if (v==4) {
                if (phase!=miss) reg(a)|=2;
            } else {
                assert(v==1);
                reg(a)=0x60202004;
                if (loseRelease && phase==miss) drop=io+1;
            }
        }
    }
    unsigned events=0;
    tone::Report test(const AnalogCal &cal,bool expected=false) {
        tone::Report r{};
        r.token=token;r.ordinal=5;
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

int main(int argc,char **argv) {
    static_assert(tone::next(token,0) && !tone::next(token,1) && !tone::next(token^1,0) &&
                  !tone::next(token^(1ull<<46),0) && !tone::next(0,UINT32_MAX));
    PXIeTomicKeys k{};
    PXIeTomicRelay relay{};
    assert(pxieTomicKeys(0,50,0,0,631,1,&k)!=PXIeTomicOK);
    assert(!pxieTomicRelay({50,0,0,631,.275},&relay));
    const auto good=internalTable();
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
    assert(argc==1);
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
            sum(bad);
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
