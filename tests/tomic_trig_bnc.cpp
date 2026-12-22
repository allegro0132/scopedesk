#include "../Shared/Headers/TomicTrigBNC.h"
#include <cassert>
#include <climits>
#include <cmath>
#include <cstring>
#include <fstream>
#include <iomanip>
#include <iostream>
#include <limits>

static uint8_t table[0x7000];

template<class T> static void put(uint32_t index, T x) {
    static_assert(sizeof x == 4);
    assert(index%4==0 && index<=sizeof table-4);
    std::memcpy(table+index,&x,4);
}

static void check() {
    std::memset(table,0xcd,sizeof table);
    using BNC=PXIeTomicBNC;
    BNC out{};
    const uint32_t h=1000000;
    assert(!pxieTomicTrigBNC(nullptr,sizeof table,h,0,1,0,0,&out));
    assert(!pxieTomicTrigBNC(table,sizeof table,h,0,1,0,0,nullptr));
    assert(!pxieTomicTrigBNC(table,sizeof table,h,0,1,0,0,&out));
    put(8040,189u);
    put(8044,83u);
    for (unsigned z:{50u,h}) for (unsigned ac:{0u,1u}) for (unsigned rise:{0u,1u}) {
        const bool high=z==h;
        const int lim=high ? 5000:2500;
        const unsigned band=high ? 300:500;
        const float slope=high ? 5270.5f:9537.5f, range=high ? 11.55f:6.12f;
        const unsigned mid=high ? 14400:8796+32*ac;
        const unsigned scale=high ? 15720:10716+32*ac;
        const unsigned zero=high ? 17040:12636+32*ac;
        const unsigned cap=high ? 720:724;
        const unsigned x=high ? 680:644;
        const unsigned low=8144+4*rise,delay=8064+4*rise;
        put(mid,31001u+ac); put(scale,range); put(zero,-0.000145f);
        put(cap,45201u); put(x,slope); put(delay,-1.375e-9f);
        put(low,2033u); put(low+32,2080u); put(low+64,1540.5f); put(low+96,1562.0f);

        auto run=[&](int mv=0,unsigned width=0) {
            return pxieTomicTrigBNC(table,sizeof table,z,ac,rise,mv,width,&out);
        };
        assert(run());
        const auto &p=out.levels;
        const auto &k=p.keys;
        assert(k.mid==mid && k.range==scale && k.zero==zero && k.slope==x);
        assert(k.lowMid==low && k.highMid==low+32 && k.lowSlope==low+64 && k.highSlope==low+96);
        assert(out.tdc.minCode==83 && out.tdc.maxCode==189 && out.delayKey==delay);
        assert(out.capacitor.offset==cap && out.capacitor.code==45201 && out.delaySeconds==-1.375e-9f);
        assert(out.relay.latch==2*(1-ac)+!high && out.relay.rangeID==(high?7u:10u));
        assert(out.relay.bandwidthID==(high?18u:19u) && out.rangeMV==unsigned(2*lim));
        assert(p.status==PXIeTomicOK && p.adc==3 && p.bandMHz==band);
        assert(p.offsetDAC==31000+ac && p.actualRange==range && p.offsetSlope==slope);
        assert(out.comparatorCenter==(ac?0.:p.actualOffset));
        const unsigned primary=rise?p.highDAC:p.lowDAC, secondary=rise?p.lowDAC:p.highDAC;
        assert(run(0,500));
        assert((rise?p.highDAC:p.lowDAC)==primary && (rise?p.lowDAC:p.highDAC)!=secondary);
        assert(run(-lim) && run(lim) && run(rise ? lim : -lim,2*lim));
        double last=-1000;
        for (int mv=-lim;mv<=lim;++mv) {
            assert(run(mv));
            double value=rise?p.highV:p.lowV;
            assert(value>=last && std::fabs(value-mv/1000.)<=range/3000.);
            assert(p.lowV<p.highV && p.highDAC<4096 && p.lowDAC<4096);
            last=value;
        }
        BNC before=out;
        assert(!run(-lim-1) && !run(lim+1) && !run(INT_MIN) && !run(INT_MAX));
        assert(!run(0,UINT_MAX) && !run(rise?-lim:lim,1) && !run(0,lim+1));
        assert(!pxieTomicTrigBNC(table,sizeof table-1,z,ac,rise,0,0,&out));
        assert(!pxieTomicTrigBNC(table,sizeof table,z+1,ac,rise,0,0,&out));
        assert(!pxieTomicTrigBNC(table,sizeof table,z,2,rise,0,0,&out));
        assert(!pxieTomicTrigBNC(table,sizeof table,z,ac,2,0,0,&out));
        for (unsigned pos:{mid,scale,zero,cap,x,delay,low,low+32,low+64,low+96,8040u,8044u}) {
            const auto saved=pxieTomicU32(table,pos);
            put(pos,0xffffffffu);
            assert(!run());
            put(pos,saved);
        }
        assert(std::memcmp(&out,&before,sizeof out)==0);
        // Slot 2 must never become a third waveform input.
        PXIeTomicKeys ignored{};
        assert(pxieTomicKeys(2,z,ac,0,2*lim,rise,&ignored)==PXIeTomicInvalid);
    }
}

// Local, offline self-test adapter. No device operations.
int main(int argc,char **argv) {
    if (argc==1) {
        check();
        std::cout<<"TRIG BNC: 60008 mV points, separate slot, timing, input aliases and refusals passed\n";
        return 0;
    }
    if (argc!=2) return 2;
    std::ifstream f(argv[1],std::ios::binary);
    if (!f.read(reinterpret_cast<char *>(table),sizeof table) || f.peek()!=EOF) return 3;
    std::cout<<std::setprecision(17);
    unsigned z,ac,rise,width;
    int mv;
    while (std::cin>>z>>ac>>rise>>mv>>width) {
        PXIeTomicBNC out{};
        if (!pxieTomicTrigBNC(table,sizeof table,z,ac,rise,mv,width,&out)) return 4;
        const auto &p=out.levels;
        const auto &k=p.keys;
        for (auto n:{k.slope,k.mid,k.range,k.zero,k.lowMid,k.lowSlope,k.highMid,k.highSlope,
                     out.capacitor.offset,out.delayKey,p.offsetDAC,out.capacitor.code,p.lowDAC,p.highDAC,
                     out.tdc.minCode,out.tdc.maxCode,out.rangeMV,out.relay.rangeID,out.relay.bandwidthID,
                     out.relay.latch}) std::cout<<n<<' ';
        std::cout<<out.relay.word<<' '<<p.actualRange<<' '<<p.actualOffset<<' '<<p.offsetSlope<<' '
                 <<out.comparatorCenter<<' '<<p.lowV<<' '<<p.highV<<' '<<out.delaySeconds<<'\n';
    }
    return std::cin.eof() ? 0 : 5;
}
