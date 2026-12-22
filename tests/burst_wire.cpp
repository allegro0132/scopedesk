#include "burst_bus.hpp"
#include "passive_bus.hpp"
#include "band_fixture.hpp"
#include "trim_bus.hpp"
#include "../Driver/Tomic/TomicInput.hpp"
#include <fstream>

using Train=analog::passive::BurstController;
using Lease=analog::passive::Lease;
static_assert(Train::target==4 && Train::pages==212 && Train::headerWords==126);

template<unsigned N=4> static void trial(bool second,std::ofstream *file,unsigned fault=0,unsigned damage=0,bool alternate=false) {
    using Train=analog::passive::TrainController<N>;
    constexpr uint64_t request=uint64_t(burst::requestTag(N))<<32;
    constexpr unsigned pages=Train::pages, commit=pages+1;
    // A1 rising +40 mV and B0 falling -40 mV exercise all four
    // input/direction pairs with the original A0 and B1 fixtures.
    const unsigned key=alternate ? (second?3:66):(second?36:33);
    PXIeTomicEdgeChoice edge{};
    assert(pxieTomicEdgeChoice(key,&edge));
    const uint64_t entry=second?457:456,token=request+key;
    auto cal=withBands(fixture());
    auto chip=std::make_unique<Chip>();
    auto trim=exercise(*chip,cal,true);
    cal.elapsed=7011;
    const unsigned span=!alternate ? 1000:N==8 ? 20000:N==16 ? 50000:second ? 5000:2000;
    const unsigned band=!alternate ? 20:second ? 300:175;
    const auto sweep=frontCheck(cal,span,band);
    auto save=[&](const auto &data) {
        if (file) file->write(reinterpret_cast<const char *>(&data),sizeof data);
    };
    uint64_t meta[16]{};
    cal.encode(meta,entry);save(meta);save(cal.image);
    trim.encode(meta,entry);save(meta);
    sweep.encode(meta,entry);save(meta);
    for (const auto &f:sweep.frame) save(f.raw);
    auto t=std::make_unique<Train>();
    auto other=std::make_unique<Train>();
    auto local=std::make_unique<analog::passive::LocalSlots<N>>();
    auto p=std::make_unique<fast::Page>();
    auto &c=*t;
    Lease l;
    uint64_t out[16]{},receipt[Train::headerWords]{};
    for (unsigned i=0;i<64;++i) {
        const auto changed=token^(uint64_t(1)<<i);
        if (changed>=request+1 && changed<=request+68) continue;
        assert(!c.begin(l,entry,changed) && l.fresh());
    }
    for (unsigned i:{0,69,255,65535}) assert(!c.begin(l,entry,request+i) && l.fresh());
    for (unsigned depth:{4,8,16}) if (depth!=N) {
        auto another=(uint64_t(burst::requestTag(depth))<<32)+key;
        assert(burst::requestedSlots(another)==depth && !c.begin(l,entry,another) && l.fresh());
    }
    assert(!local->begin(l,entry,token) && !c.begin(l,0,token) && !c.begin(l,entry,uint32_t(token)));
    assert(c.begin(l,entry,token) && l.stimulus && c.owns(l) && !local->owns(l));
    assert(!c.begin(l,entry,token) && !other->begin(l,entry,token) && !l.query(entry,out));
    StepsBus<N> bus(edge.input);
    bus.board.rising=edge.rising;
    bus.board.spanMV=span;
    bus.board.bandMHz=band;
    for (unsigned j=0;j<2;++j) bus.board.zeroCode[j]=sweep.profile.bias[j][analog::center];
    bus.mixedTriplets=alternate;
    unsigned released=0;
    assert(c.session.acquire(&bus,7,bus,&bus.board.available,&cal,&sweep,c.key,bus,
        [&](auto *pool,const auto &){assert(pool==&bus && !bus.cmd);++released;}));
    assert(released==1 && c.bootstrap(l,*p,out) && !c.bootstrap(l,*p,out));
    assert(c.session.outcome().encode(receipt,entry) && !std::memcmp(receipt,p.get(),sizeof receipt));
    assert(!std::memcmp(out,receipt,sizeof out) && !l.query(entry,out));
    save(receipt);
    unsigned n=0;
    auto read=[&](auto &w) {
        assert(w.slot<N && w.resuming==bool(n) && !bus.cmd && bus.masters==1 && !bus.board.pulses);
        if (++n==fault) return false;
        StepBus wave;
        wave.burstShape=true;
        wave.second=edge.input;
        wave.invertPolarity=(edge.input==edge.rising);
        wave.injection=damage;
        wave.initial=wave.payloadBytes=w.limit;
        wave.stride=w.slotSpan;
        wave.slot=w.slot;
        wave.seek=w.seek;
        if (w.resuming) wave.reg(0x24800)=0x402;
        assert(w.begin());
        Test probe(&wave,7,wave,wave,w.bus,&w);
        probe.run(true);
        assert(!wave.cmd && wave.completed==3 && w.qualified());
        return true;
    };
    for (unsigned i=1;i<=Train::pages;++i) {
        assert(l.permits(PXIeManualPage) && !l.permits(PXIeInputPage) && !l.permits(PXIeManualBegin));
        assert(!other->advance(l,*p,entry,i,out,read) && !local->advance(l,*p,entry,i,out,read) &&
               !c.advance(l,*p,entry+1,i,out,read) && !c.advance(l,*p,entry,i-1,out,read) &&
               !c.advance(l,*p,entry,i+1,out,read) && !c.commit(l,*p,entry,commit,out));
        if (!c.advance(l,*p,entry,i,out,read)) {
            assert((fault || damage) && !l.closed() && !l.permits(PXIeManualBegin) && !l.query(entry,out));
            if (fault) assert(n==fault && c.last.number==n);
            if (damage) assert(c.session.fault()==fast::Fault::response);
            auto bytes=reinterpret_cast<const uint8_t *>(p.get());
            for (unsigned j=0;j<sizeof *p;++j) assert(!bytes[j]);
            return;
        }
        assert(!std::memcmp(out,p->receipt,sizeof out) && out[0]==receipt[0] && out[1]==entry && out[2]==i &&
               out[5]==n && out[9]==(i==pages) && out[10]==edge.input && out[11]==edge.rising &&
               out[12]==c.key && !out[13] && !out[14] && !out[15]);
        save(*p);
    }
    assert(!fault && !damage && l.permits(PXIeManualCommit) && !l.permits(PXIeManualPage));
    assert(!c.commit(l,*p,entry,pages,out) && !c.commit(l,*p,entry+1,commit,out) &&
           !other->commit(l,*p,entry,commit,out) && c.commit(l,*p,entry,commit,out));
    assert(out[9]==2 && !l.repeatable() && !l.resumable() && l.closed() && !c.commit(l,*p,entry,commit,out));
    assert(!l.permits(PXIeManualBegin) && !l.permits(PXIeInputBegin) && !other->begin(l,entry,token));
    assert(l.query(entry,out) && !std::memcmp(receipt,out,sizeof out));
    assert(l.stimulusSetting==receipt[2]);
    for (const auto otherSetting:{receipt[2]^uint64_t(1),uint64_t((1000ull<<32)|key),uint64_t((2000ull<<32)|key)}) {
        if (otherSetting==receipt[2]) continue;
        auto tampered=l;
        tampered.receipt[2]=otherSetting;
        assert(!tampered.query(entry,out));
        tampered=l;
        tampered.stimulusSetting=otherSetting;
        assert(!tampered.query(entry,out));
    }
    auto wrong=l; wrong.target=N==4 ? 16:4;
    assert(!wrong.query(entry,out) && !c.owns(wrong));
    auto fake=l; fake.stimulus=false;
    assert(!fake.query(entry,out) && !c.owns(fake));
    std::printf("Burst: input %u, %u analog references, %u pages, %u physical reads\n",
                edge.input,Train::target,Train::pages,n);
}

int main(int argc,char **argv) {
    if (argc==4 && std::strcmp(argv[1],"--steps")==0) {
        const bool wide=std::strcmp(argv[2],"16")==0;
        assert(wide || std::strcmp(argv[2],"8")==0);
        std::ofstream output;
        if (std::strcmp(argv[3],"-")!=0) output.open(argv[3],std::ios::binary);
        auto file=output.is_open()?&output:nullptr;
        assert(file || std::strcmp(argv[3],"-")==0);
        if (wide) {
            trial<16>(true,file,0,0,true);
            trial<16>(false,nullptr,16*689);
            trial<16>(true,nullptr,0,2);
        } else {
            trial<8>(false,file,0,0,true);
            trial<8>(true,nullptr,8*689);
            trial<8>(false,nullptr,0,3);
        }
        assert(!file || output.good());
        return 0;
    }
    assert(argc==1 || argc==2 || (argc==3 && std::strcmp(argv[2],"--alternate")==0));
    std::ofstream f;
    if (argc>=2) f.open(argv[1],std::ios::binary);
    for (bool second:{false,true}) {
        trial(second,argc==1 ? nullptr:&f,0,0,argc==3);
        for (unsigned i:{1,3,16,695,1390,2756}) trial(second,nullptr,i);
        for (unsigned i=1;i<=9;++i) trial(second,nullptr,0,i);
    }
    assert(argc==1 || f.good());
    std::puts("Burst transport: 424 pages, 12 incomplete reads, 18 malformed responses, receipt and lease isolation passed");
}
