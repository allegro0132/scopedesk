#include <cstring>
#include "passive_bus.hpp"
#include "band_fixture.hpp"
#include "trim_bus.hpp"

// Full calibrated model plans, intentionally distinct per PCI endpoint.
int main(int argc,char **argv) {
    const bool bulk=argc==3 && !std::strcmp(argv[2],"--bulk");
    assert(argc==2 || bulk);
    std::ofstream file(argv[1],std::ios::binary);
    auto send=[&](const auto &v) {file.write(reinterpret_cast<const char *>(&v),sizeof v);};
    for (unsigned index=0;index<(bulk ? 1u:13u);++index) {
        const uint64_t id=index>=11 ? 0x721+index-11:index>=9 ? 456:index>=7 ? 0x721+index-7:
            (index<2 || index>=4 ? 456:0x721+index-2);
        auto cal=withBands(fixture((index==3 || index==8 || index==12) ? 510:480));
        if (index>=4) cal=terminatedBands(cal);
        auto chip=std::make_unique<Chip>();
        auto trim=exercise(*chip,cal,true);
        constexpr unsigned spans[]={10000,1000,10000,10000,1000,50,5000,1000,2000,50000,50,1000,2000};
        constexpr unsigned bands[]={20,300,175,300,300,20,300,175,300,20,300,175,300};
        constexpr unsigned other[]={2000,5000,50000,100},filters[]={300,175,20,175};
        auto sweep=frontCheck(cal,bulk ? 1000:spans[index],bands[index],index>=9 ? other[index-9]:0,index>=9 ? filters[index-9]:0);
        cal.elapsed=7011;
        uint64_t meta[16]{};
        cal.encode(meta,id);send(meta);send(cal.image);
        trim.encode(meta,id);send(meta);
        sweep.encode(meta,id);send(meta);
        for (const auto &frame:sweep.frame) send(frame.raw);
    }
    assert(file.good());
}
