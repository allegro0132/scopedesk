#include <cassert>
#include <initializer_list>
#include "../Driver/Topaz/TopazFleet.hpp"
#include "../Shared/Headers/PXIeSupport.h"
using namespace topaz;

constexpr Pin one[]={{13,0x2100,9}};
constexpr Pin three[]={{10,0x100,7},{11,0x600,0},{12,0x800,14}};
constexpr Pin pair[]={{10,0x100,3},{11,0x600,2}};
constexpr Pin aliases[]={{10,0x100,7},{11,0x100,0}};
constexpr Pin duplicate[]={{10,0x100,7},{10,0x200,0}};
constexpr Pin repeatedPort[]={{10,0x100,7},{11,0x200,7}};
constexpr Pin controller[]={{10,0x100,4}};
constexpr Fleet solo(one), group(three), old(pair);
static_assert(solo.valid() && group.valid() && old.valid());
static_assert(!solo.a.enabled && !group.b.enabled && old.a.entry==11 && old.b.entry==10);
static_assert(!Fleet(aliases).valid() && !Fleet(duplicate).valid() && !Fleet(repeatedPort).valid());
static_assert(!Fleet(controller).valid());
static_assert(attach(group,123,0x600,Policy::chassis,true).matches(group,123,0x600));
static_assert(!attach(group,10,0x600,Policy::chassis,true).entry);
static_assert(!attach(group,11,0x600,Policy::chassis,false).entry);
static_assert(!attach(group,11,0x600,Policy::exact,true).entry);
static_assert(!attach(solo,12,0x100,Policy::chassis,true).entry);
static_assert(!attach(group,123,0x600,Policy::chassis,true).matches(group,11,0x600));
static_assert(!attach(group,123,0x600,Policy::chassis,true).matches(group,123,0x100));

int main() {
    Pin all[255]{};
    for (unsigned i=0;i<255;++i)
        all[i]={0x1000+i,(i+1)<<8,uint8_t(i<4 ? i:i+1)};
    const Fleet full(all);
    assert(full.valid() && full.count==255 && !full.contains(4));
    for (unsigned i=0;i<255;++i) {
        const auto &p=all[i];
        auto pin=attach(full,p.entry,p.address,Policy::chassis,true);
        assert(pin.entry==p.entry && pin.port==p.port);
        bool sender=false;
        const auto word=PXIeFleetJointRequest(2,p.port,255,255);
        assert(full.joint(word,2,p.port,sender) && sender==(p.port==255));
        assert(!full.joint(word,4,p.port,sender));
    }
    for (unsigned slots : {2u,4u,8u,16u}) {
        bool tx=false;
        const auto word=PXIeFleetJointRequest(slots,0,0,3);
        assert(group.joint(word,slots,0,tx) && tx);
        const auto bulk=PXIeJointBlockRequest(word);
        assert(bulk==(word|0x1000u) && !PXIeJointBlockRequest(bulk));
        assert(!PXIeJointBlockRequest(word|(1ull<<31)) && !PXIeJointBlockRequest(0));
        assert(group.joint(bulk&~uint64_t(PXIeJointBlockFlag),slots,0,tx) && tx);
        const auto listen=PXIeFleetJointRequest(slots,7,0,3);
        assert(group.joint(listen,slots,7,tx) && !tx);
        assert(!group.joint(word,slots,7,tx) && !group.joint(word,1,0,tx));
        assert(!group.joint(listen|(1ull<<31),slots,7,tx));
        assert(!group.joint(PXIeFleetJointRequest(slots,7,3,2),slots,7,tx));
        assert(!group.joint(PXIeFleetJointRequest(slots,7,0,4),slots,7,tx));
        assert(!solo.joint(word,slots,0,tx) && !old.joint(word,slots,0,tx));
    }
    for (const auto &source:three) for (const auto &member:three) {
        bool tx=false;
        const auto token=source.port==member.port ? 0x2102u:3u;
        const auto test=PXIeBufferTestRequest(member.port,source.port);
        assert(group.bufferTest(test,2,member.port,token,tx) && tx==(token==0x2102u));
        const auto optimized=PXIeJointBlockRequest(test);
        assert(optimized==(test|0x1000u) && !PXIeJointBlockRequest(optimized));
        assert(!group.joint(optimized&~uint64_t(PXIeJointBlockFlag),2,member.port,tx));
        assert(!group.joint(test,2,member.port,tx));
        assert(!group.bufferTest(test,2,member.port,token+1,tx));
        assert(!group.bufferTest(test,4,member.port,token,tx));
        assert(!group.bufferTest(test^(1ull<<24),2,member.port,token,tx));
        assert(!group.bufferTest(PXIeFleetJointRequest(2,member.port,source.port,2),2,member.port,token,tx));
        assert(!solo.bufferTest(test,2,member.port,token,tx));
        auto r=PXIeFleetRollingRequest(65535,member.port,source.port,3);
        assert(r>>48==0x464c && uint8_t(r>>40)==member.port && uint8_t(r>>32)==source.port);
        assert(uint16_t(r>>16)==3 && uint16_t(r)==65535 && r!=PXIeRollingPairRequest(65535));
    }
    assert(!PXIeFleetRollingRequest(1,2,4,3) && !PXIeFleetRollingRequest(65536,2,3,2));
    assert(!PXIeFleetRollingRequest(0,2,3,2) && !PXIeFleetRollingRequest(1,256,3,2));
    assert(!PXIeFleetRollingRequest(1,2,3,1) && !PXIeFleetRollingRequest(1,2,3,256));
}
