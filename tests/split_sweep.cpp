#include "band_fixture.hpp"
#include <cstdio>
#include <fstream>
#include <set>

static constexpr unsigned spans[]={50,100,200,500,1000,2000,5000,10000,20000,50000};
static constexpr unsigned bands[]={20,175,300};
static unsigned field(unsigned n) {
    return pxieTomicLivePreset(spans[n%10],bands[n/10]);
}

static analog::Sweep trial(AnalogBus &bus,const AnalogCal &cal,unsigned a,unsigned b,bool expected) {
    bus.spanMV=spans[a%10];
    bus.bandMHz=bands[a/10];
    bus.span1MV=spans[b%10];
    bus.band1MHz=bands[b/10];
    analog::Sweep s{};
    const auto key=pxieTomicSweepKey(field(a),field(b),PXIeStampAPI);
    analog::Qualify<AnalogBus,AnalogBus> runner(&bus,7,bus,s,&bus.available);
    runner.run(&cal,key);
    const auto accesses=bus.access;
    runner.run(&cal,key);
    if (s.ok()!=expected) std::fprintf(stderr,"sweep %u/%u stage=%u fault=%u\n",a,b,s.stage,unsigned(s.control.error));
    assert(s.ok()==expected && s.control.finished && !bus.cmd && !bus.accessesAfterLost && bus.access==accesses);
    if (!expected) return s;
    assert(bus.phase==7 && !bus.latch && bus.source==0x80 && bus.events==2 && bus.reg(0x2024c)==2);
    assert(s.mask[0]==3 && s.mask[1]==12 && s.profile.key()==key);
    assert(bus.relayStates==std::vector<unsigned>({2,10,10,10,10,10,10,10,8,0}));
    assert(s.profile.split()==(a!=b));
    if (a!=b) {
        assert(!s.profile.word());
        analog::Profile scalar;
        assert(!scalar.resolve(cal,true,key));
        auto broken=s;
        broken.issued[1]^=1ull<<32;
        assert(!broken.ok());
    }
    for (unsigned i:{0u,1u}) {
        const auto item=i ? b:a;
        analog::Profile again;
        assert(again.resolve(cal,true,field(item)));
        assert(s.issued[i]==trialWord(spans[item%10],bands[item/10]) && s.profile.word(i)==s.issued[i]);
        assert(s.profile.cap[i]==again.cap[i] && s.profile.low[i]==again.low[i] && s.profile.high[i]==again.high[i]);
        for (unsigned j=0;j<3;++j) assert(s.profile.bias[i][j]==again.bias[i][j]);
        assert(!bus.cap[i] && bus.codes[i]==32768);
    }
    return s;
}

int main(int argc,char **argv) {
    std::set<uint32_t> valid;
    const auto cal=withBands(tableFixture());
    const bool numeric=argc==2 && std::string(argv[1])=="--table";
    AnalogCal hardware=cal;
    std::ofstream stream;
    if (numeric) {
        assert(std::fread(hardware.image,1,sizeof hardware.image,stdin)==sizeof hardware.image);
        assert(std::fgetc(stdin)==EOF);
        // Python verifies the archived numeric bytes before invoking us.
        // The archive omits identity fields and checksum words. Rebuild
        // the checksums only on this private, non-device copy.
        auto original=hardware;
        resealModel(hardware);
        for (const auto area:topaz::calibration::sections)
            assert(!std::memcmp(hardware.image+area.begin,original.image+area.begin,area.end-area.begin));
    } else if (argc==2) {
        stream.open(argv[1],std::ios::binary);
        stream.write(reinterpret_cast<const char *>(cal.image),sizeof cal.image);
    } else assert(argc==1);
    for (unsigned a=0;a<30;++a) for (unsigned b=0;b<30;++b) {
        const auto key=pxieTomicSweepKey(field(a),field(b),PXIeStampAPI);
        assert(key==(a==b ? field(a):0xd000u+30*a+b));
        assert(valid.insert(key).second);
        assert(pxieTomicSweepMember(key,PXIeStampAPI,0)==field(a));
        assert(pxieTomicSweepMember(key,PXIeStampAPI,1)==field(b));
        assert(!pxieTomicSweepMember(key,PXIeStampAPI,2));
        assert((a==b)==bool(pxieTomicSweepMember(key,PXIeDualPresetAPI-1,0)));
        assert((a==b)==bool(pxieTomicSweepKey(field(a),field(b),PXIeDualPresetAPI-1)));
        if (numeric) {
            analog::Profile p;
            assert(p.resolveSweep(hardware,key));
            std::printf("%u",key);
            for (unsigned i=0;i<2;++i)
                std::printf(" %llu %u %u %u %u %u %u",(unsigned long long)p.word(i),
                    p.bias[i][0],p.bias[i][1],p.bias[i][2],p.cap[i],p.low[i],p.high[i]);
            std::puts("");
            continue;
        }
        AnalogBus bus;
        auto s=trial(bus,cal,a,b,true);
        if (stream.is_open()) {
            uint64_t meta[16]{};
            s.encode(meta,0x1c8);
            stream.write(reinterpret_cast<char *>(meta),sizeof meta);
            for (auto &f:s.frame) stream.write(reinterpret_cast<char *>(f.raw),sizeof f.raw);
            assert(stream.good());
        }
    }
    if (numeric) return 0;
    assert(valid.size()==900);
    for (uint64_t n=0;n<65536;++n) {
        for (unsigned i:{0u,1u}) {
            assert(bool(pxieTomicSweepMember(n,PXIeStampAPI,i))==(valid.count(n)!=0));
            assert(!pxieTomicSweepMember(n|(1ull<<32),PXIeStampAPI,i));
            assert(!pxieTomicSweepMember(n,PXIeStampAPI+1,i));
        }
    }
    unsigned faults=0;
    for (unsigned a:{0u,29u}) {
        const unsigned b=29-a;
        AnalogBus original;
        trial(original,cal,a,b,true);
        for (unsigned k=1;k<=original.access;++k) {
            AnalogBus bus;
            bus.lostAt=k;
            trial(bus,cal,a,b,false);
            ++faults;
        }
        for (unsigned k=1;k<=original.serialReads;++k) {
            AnalogBus bus;
            bus.failReady=k;
            trial(bus,cal,a,b,false);
            assert(bus.sent==k/2);
            ++faults;
        }
        for (unsigned i:{0u,1u}) {
            AnalogBus bus;
            auto bad=cal;
            PXIeTomicKeys row{};
            const auto ch=i ? b:a;
            assert(pxieTomicKeys(i,1000000,0,ch==29 ? 0:20,spans[ch%10],1,&row)==PXIeTomicOK);
            std::memset(bad.image+row.range,0,4);
            resealModel(bad);
            trial(bus,bad,a,b,false);
            assert(!bus.writes);
            ++faults;
        }
    }
    std::printf("Independent span and filter: 900 sweeps, 6300 FIFO frames, all selectors and %u aborts passed\n",faults);
}
