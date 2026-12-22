#include "manual_bus.hpp"
#include "band_fixture.hpp"
#include "trim_bus.hpp"
#include "../Driver/Tomic/TomicInput.hpp"
#include <fstream>

using Base=passive::LocalController;
static constexpr uint64_t entry=456;
struct ManualWave:WaveBus {
    unsigned transition=0;
    void MemoryWrite32(unsigned b,unsigned a,uint32_t v) {
        WaveBus::MemoryWrite32(b,a,v);
        if (a!=0x21088 || v!=16 || fault) return;
        // Independent of seek boundaries. Every lane and slot is distinct.
        for (unsigned j=0;j<initial/8;++j) {
            const unsigned group=(seek/8+j)%(PXIeCrossStride/8);
            uint64_t out=0;
            for (unsigned lane=0;lane<4;++lane) {
                int x=int((group+lane*3+slot)%31)-15+int(lane*5+slot*2);
                if (transition) {
                    const unsigned elected=transition==PXIeReturnA ? 0:1;
                    x=int((group+lane)%5)-2;
                    if (lane/2==elected) {
                        const int sign=elected ? -1:1;
                        const unsigned ref=(slot ? 335000u:328125u)*8u;
                        x+=sign*(slot && group>=ref+631 ? 23:-25);
                        if (slot && lane%2 && group==ref+855) x+=sign*105;
                        if (slot && lane%2 && group==ref+900) x-=sign*60;
                    }
                } else if (group%65537==lane) x=slot ? -512:511;
                out|=uint64_t(uint16_t(unsigned(x)<<6))<<(16*lane);
            }
            pxie::putLE64(data[0]+8*j,out);
        }
    }
};

static void trial(const AnalogCal &cal,const analog::Sweep &s,unsigned fail,std::ofstream &file,unsigned transition=0,unsigned position=0,passive::Lease *series=nullptr) {
    const auto key=transition ? transition:position ? position:s.profile.key();
    auto instance=std::make_unique<Base>();
    auto &c=*instance;
    auto memory=std::make_unique<passive::Page>();
    auto &page=*memory;
    passive::Lease l=series ? *series:passive::Lease{};
    uint64_t answer[16]{},saved[16]{},receipt[64]{};
    const auto old=l.history.completed;
    const uint64_t token=(uint64_t(old)<<32)|key;
    if (old) {
        assert(l.repeatable() && l.permits(PXIeManualBegin) && !l.permits(PXIeInputBegin));
        assert(!c.begin(l,entry,key) && !c.begin(l,entry+1,token) &&
               !c.begin(l,entry,token+(1ull<<32)) && !c.begin(l,entry,(uint64_t(old)<<32)|PXIeReturnA));
        assert(l.query(entry,answer) && !c.entry);
        auto damaged=l;
        damaged.receipt[10]^=1ull<<40;
        assert(!damaged.repeatable() && !c.begin(damaged,entry,token));
    }
    assert(!c.begin(l,0,key) && !c.begin(l,entry,0) && !c.begin(l,entry,9) &&
           !c.begin(l,entry,key|0x10000000) && !c.begin(l,entry,UINT64_MAX));
    assert(c.begin(l,entry,token) && l.internal && !c.begin(l,entry,token) && !l.query(entry,answer));
    auto stranger=std::make_unique<Base>();
    assert(!stranger->begin(l,entry,token) && !stranger->begin(l,entry,token+(1ull<<32)));
    assert(!l.permits(PXIeInputBegin) && !l.permits(PXIeManualBegin));
    auto chip=std::make_unique<ManualBus>(s.profile.rangeMV,s.profile.bandMHz);
    auto &d=*chip;
    d.returnKey=transition;
    d.serial.loadMask=key>>26;
    if (s.profile.split()) {
        PXIeTomicPreset other{};
        PXIeTomicPosition pos{};
        assert(pxieTomicPairMember(s.profile.key(),PXIeStampAPI,1,&other));
        assert(manual::matches(key,s.profile.key(),true,false));
        assert(!manual::matches(key,s.profile.member(0),true,false));
        assert(!manual::matches(key,s.profile.member(1),true,false));
        assert(!pxieTomicLocalPosition(key,PXIeSplitLocalAPI-1,&pos));
        assert(!pxieTomicListenerSetting(key,PXIeJointSweepAPI-1,&pos));
        assert(!!pxieTomicListenerSetting(key,PXIeStampAPI,&pos)==!!(key>>16));
        if (key>>16) assert(pos.preset==(key&0xffff) && pos.loadMask==(key>>26));
        d.serial.span1MV=other.rangeMV;
        d.serial.band1MHz=other.bandMHz;
    }
    if (old) d.repeat(old);
    if (fail==1) d.issue=13;
    bool released=false;
    auto release=[&](auto *pool,const auto &) {
        assert(!d.cmd && !released && &d==pool && !l.query(entry,answer));
        released=true;
    };
    const bool armed=c.session.acquire(&d,7,d,&d.board.available,&cal,&s,key,d,release,c.prior);
    assert(released && !c.session.acquire(&d,7,d,&d.board.available,&cal,&s,key,d,release));
    const auto aborted=[&] {
        assert(l.phase==passive::Phase::fault && !l.query(entry,saved) && !c.begin(l,entry,key));
        assert(!l.permits(PXIeManualBegin) && !stranger->begin(l,entry,token) &&
               !stranger->begin(l,entry,token+(1ull<<32)) && l.history.completed==old);
        const auto *raw=reinterpret_cast<const uint8_t *>(&page);
        for (unsigned i=0;i<sizeof page;++i) assert(raw[i]==0);
    };
    const bool start=c.bootstrap(l,page,answer);
    if (fail==1) {
        assert(!armed && !start && c.error==fast::Failure::timing);
        aborted();
        return;
    }
    assert(armed && start && !c.bootstrap(l,page,answer) && !l.query(entry,saved));
    const auto &out=c.session.outcome();
    assert(out.encode(receipt,entry) && !std::memcmp(receipt,&page,sizeof receipt));
    assert((receipt[0]>>32)==PXIeManualMarker && unsigned(receipt[2])==key);
    const bool save=file.is_open() && !fail;
    if (save) file.write(reinterpret_cast<const char *>(receipt),sizeof receipt);
    unsigned n=0;
    auto run=[&](auto &w) {
        assert(w.resuming==bool(n || old) && !d.cmd && d.masters==1 && d.board.pulses==2);
        if (++n==fail) return false;
        ManualWave bus;
        bus.transition=transition;
        bus.initial=bus.payloadBytes=w.limit;
        bus.stride=w.slotSpan;
        bus.slot=w.slot;
        bus.seek=w.seek;
        if (w.resuming) bus.reg(0x24800)=0x402;
        assert(w.begin());
        Test probe(&bus,7,bus,bus,w.bus,&w);
        probe.run(true);
        assert(!bus.cmd && bus.completed==3 && w.qualified());
        return true;
    };
    auto other=std::make_unique<passive::Controller>();
    assert(!other->begin(l,entry,9));
    for (unsigned i=1;i<=106;++i) {
        assert(l.permits(PXIeManualPage) && !l.permits(PXIeInputPage));
        assert(!l.permits(PXIeManualBegin) && !stranger->begin(l,entry,token+(1ull<<32)));
        assert(!stranger->advance(l,page,entry,i,answer,run));
        assert(!c.advance(l,page,entry+1,i,answer,run) && !c.advance(l,page,entry,i-1,answer,run) &&
            !c.advance(l,page,entry,i+1,answer,run) && !other->advance(l,page,entry,i,answer,run) &&
            !c.commit(l,page,entry,107,answer));
        if (!c.advance(l,page,entry,i,answer,run)) {
            assert(fail && n==fail && c.error==fast::Failure::transfer && c.last.number==n);
            aborted();
            return;
        }
        assert(!std::memcmp(page.receipt,answer,sizeof answer) && answer[2]==i && answer[9]==(i==106) &&
               answer[10]==2 && !answer[11] && !answer[12] && (answer[0]>>32)==PXIeManualMarker);
        assert(answer[13]==(old ? manual::pair(old+1,key):0) && answer[14]==receipt[56] &&
               answer[15]==receipt[57]);
        if (save) file.write(reinterpret_cast<const char *>(&page),sizeof page);
    }
    assert(!fail && !l.permits(PXIeInputCommit) && l.permits(PXIeManualCommit));
    assert(!c.commit(l,page,entry+1,107,saved) && !c.commit(l,page,entry,106,saved));
    assert(!l.permits(PXIeManualBegin) && !stranger->begin(l,entry,token+(1ull<<32)));
    assert(!stranger->commit(l,page,entry,107,saved));
    assert(c.commit(l,page,entry,107,saved) && !c.commit(l,page,entry,107,saved));
    assert(!stranger->begin(l,entry,token));
    if (!transition) {
        assert(l.history.completed==old+1 && l.history.reference==out.timing.eventValue(3,true));
        assert(!c.owns(l));
    }
    assert(l.repeatable()==(!transition && old<3) && l.permits(PXIeManualBegin)==l.repeatable());
    if (!l.repeatable()) assert(!stranger->begin(l,entry,token+(1ull<<32)));
    if (series) *series=l;
    answer[9]=2;
    assert(!std::memcmp(saved,answer,sizeof saved) && l.permits(PXIeManualQuery) && !l.permits(PXIeInputQuery));
    assert(!l.query(0,saved) && !l.query(entry,nullptr) && !l.query(entry+1,saved) &&
           l.query(entry,saved) && !std::memcmp(saved,receipt,sizeof saved));
}

int main(int argc,char **argv) {
    std::ofstream file;
    const bool again=argc==3 && std::strcmp(argv[2],"--again")==0;
    const bool small=argc==3 && std::strcmp(argv[2],"--small")==0;
    const bool minimum=argc==3 && std::strcmp(argv[2],"--50mv")==0;
    const bool wide=argc==3 && std::strcmp(argv[2],"--wide")==0;
    const bool coupled=argc==3 && std::strcmp(argv[2],"--coupling")==0;
    const bool mixed=argc==3 && std::strcmp(argv[2],"--mixed")==0;
    const bool load=mixed || (argc==3 && std::strcmp(argv[2],"--load")==0);
    const bool positions=load || coupled || wide || minimum || small || (argc==3 && std::strcmp(argv[2],"--positions")==0);
    assert(argc==1 || argc==2 || again || positions || (argc==3 && std::strcmp(argv[2],"--returns")==0));
    if (argc>=2) file.open(argv[1],std::ios::binary);
    const auto write=[&](const auto &t) {
        if (file.is_open()) file.write(reinterpret_cast<const char *>(&t),sizeof t);
    };
    auto cal=withBands(fixture());
    if (load) cal=terminatedBands(cal);
    auto chip=std::make_unique<Chip>();
    auto trim=exercise(*chip,cal,true);
    cal.elapsed=7011;
    uint64_t meta[16]{};
    cal.encode(meta,entry);
    write(meta);write(cal.image);
    trim.encode(meta,entry);write(meta);
    if (again) {
        passive::Lease lease;
        const auto s=frontCheck(cal,10000,20);
        s.encode(meta,entry);write(meta);
        for (const auto &f:s.frame) write(f.raw);
        const int x[]={0,-3,0,0},y[]={0,0,3,0};
        for (unsigned n=0;n<4;++n) {
            const auto position=pxieTomicPositionKey(s.profile.key(),x[n],y[n]);
            for (unsigned i:{1u,2u,690u,1378u,0u}) trial(cal,s,i,file,0,position,&lease);
            assert(lease.history.completed==n+1 && lease.history.reference==865000+2000000*n);
        }
        assert(file.good() && !lease.repeatable());
        std::printf("Local rearm: 4 pairs, 424 pages, 16 transfer faults, no fifth round or replay\n");
        return 0;
    }
    if (argc==3 && !positions) {
        for (unsigned key:{PXIeReturnA,PXIeReturnB}) {
            auto s=frontCheck(cal,2000,20);
            s.encode(meta,entry);write(meta);
            for (const auto &f:s.frame) write(f.raw);
            for (unsigned i:{1u,2u,14u,689u,690u,1378u,0u}) trial(cal,s,i,file,key);
        }
        assert(file.good());
        std::printf("Return transport: two scenarios, 212 pages and 12 failures passed\n");
        return 0;
    }
    for (unsigned pair:{0u,1u}) {
        const unsigned mv=load ? (pair ? 5000:50) : wide ? (pair ? 50000:20000) : minimum ? (pair ? 200:50) : small ? (pair ? 500 : 100) : (pair ? 10000 : 1000);
        auto s=frontCheck(cal,mv,!pair?20:300,mixed ? (pair ? 100:50000):0,mixed ? (pair ? 175:300):0);
        s.encode(meta,entry);write(meta);
        for (const auto &f:s.frame) write(f.raw);
        const auto position=mixed ? pxieTomicRingKey(s.profile.key(),pair?0:-4,pair?-3:3,pair+1,pair?3:1):
                            load ? pxieTomicManualKey(s.profile.key(),pair?0:-4,pair?0:3,pair+1,pair?3:1) : positions ? pxieTomicCoupledKey(s.profile.key(),!pair?-4:2,!pair?3:-1,coupled ? pair+1:0):0;
        for (unsigned i:{1u,2u,14u,689u,690u,1378u,0u}) trial(cal,s,i,file,0,position);
    }
    if (argc==2) assert(file.good());
    std::printf("Manual transport: 2 committed pairs, 212 pages, 12 injected faults and cross-mode isolation passed\n");
}
