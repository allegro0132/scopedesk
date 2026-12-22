#define PXIE_TEST_BULK 1
#include "manual_bus.hpp"
#include <iostream>
#include <type_traits>
#ifdef PXIE_TEST_PAGES
#include "page_bus.hpp"
#endif
#include "band_fixture.hpp"
#include "trim_bus.hpp"
#include "../Driver/Tomic/TomicInput.hpp"
#include <fstream>

static constexpr uint64_t id=456;

// A deterministic function of physical slot and address. This must
// reproduce the same sample on both sides of every split and overlap.
struct LocalSlotsWave: WaveBus {
    void MemoryWrite32(unsigned b,unsigned a,uint32_t v) {
        WaveBus::MemoryWrite32(b,a,v);
        if (a!=0x21088 || v!=16 || fault) return;
        for (unsigned i=0;i<initial/8;++i) {
            unsigned pos=(seek/8+i)%(stride/8);
            uint64_t word=0;
            for (unsigned lane=0;lane<4;++lane) {
                int code=int((pos*37+slot*79+lane*3)%1024)-512;
                word|=uint64_t(uint16_t(unsigned(code)<<6))<<(16*lane);
            }
            pxie::putLE64(data[0]+8*i,word);
        }
    }
};

template<unsigned N,bool bulk=false>
static void test(const AnalogCal &cal,const analog::Sweep &s,unsigned damage,std::ostream *file,unsigned position=0) {
    using Local=std::conditional_t<bulk,passive::BufferedSlots<N>,passive::LocalSlots<N>>;
    constexpr unsigned frames=bulk ? 60:689;
    constexpr unsigned late=bulk ? 72:701;
    using Outcome=manual::SlotReport<N>;
    constexpr auto marker=N==4?PXIeLocalFourMarker:N==8?PXIeLocalEightMarker:PXIeLocalSixteenMarker;
    constexpr uint64_t tag=uint64_t(N==4 ? PXIeLocalFourRequest:N==8 ? PXIeLocalEightRequest:PXIeLocalSixteenRequest)<<32;
    static_assert(Local::headerWords==Outcome::wordCount && Local::pages==(bulk ? 45:53)*N &&
                  Local::headerWords==(N==4 ? 78:N==8 ? 106:162));
    const auto key=position ? position:s.profile.key();
    auto handle=std::make_unique<Local>();
    auto &ctl=*handle;
    auto p=std::make_unique<passive::Page>();
    auto &page=*p;
    auto stranger=std::make_unique<Local>();
    passive::Lease lease;
    uint64_t answer[16]{},saved[16]{},receipt[Local::headerWords]{};
    const uint64_t token=tag|key;
    assert(!ctl.begin(lease,id,key) && !ctl.begin(lease,0,token) && !ctl.begin(lease,id,tag|PXIeReturnA));
    for (unsigned i=32;i<64;++i) assert(!ctl.begin(lease,id,token^(1ull<<i)));
    assert(!passive::requestedSlots(token) && !manual::requestedSlots((uint64_t(PXIeSixteenRequest)<<32)|key));
    if constexpr (N==16) {
        for (unsigned other:{unsigned(PXIeLocalFourRequest),unsigned(PXIeLocalEightRequest),12u,16u})
            assert(!ctl.begin(lease,id,(uint64_t(other)<<32)|key));
        assert(lease.fresh());
    }
    assert(ctl.begin(lease,id,token) && !ctl.begin(lease,id,token) && !stranger->begin(lease,id,token));
    assert(lease.internal && lease.target==N && !lease.query(id,answer));
    auto chip=std::make_unique<ManualBus>(s.profile.rangeMV,s.profile.bandMHz,N);
    auto &d=*chip;
    d.serial.loadMask=key>>26;
    d.damage=damage;
    bool released=false;
    auto release=[&](auto *pool,const auto &) {
        assert(!d.cmd && !released && &d==pool && !lease.query(id,answer));
        released=true;
    };
    const bool acquired=ctl.session.acquire(&d,7,d,&d.board.available,&cal,&s,key,d,release);
    assert(released && !ctl.session.acquire(&d,7,d,&d.board.available,&cal,&s,key,d,release));
    const bool ready=ctl.bootstrap(lease,page,answer);
    const auto &out=ctl.session.outcome();
    auto failed=[&] {
        assert(lease.phase==passive::Phase::fault && !lease.query(id,saved) && !lease.permits(PXIeManualBegin));
        assert(!stranger->begin(lease,id,token) && !lease.history.completed);
        auto *q=reinterpret_cast<uint8_t *>(&page);
        for (unsigned i=0;i<sizeof page;++i) assert(!q[i]);
    };
    if (damage>=23) {
        assert(!ready && !acquired && !out.ok() && !out.encode(receipt,id));
        assert(!d.masters && !d.grants && !d.startedOnce && !d.cmd && !d.board.arm && out.edge.returned);
        assert(!ctl.session.framesRead() && !ctl.session.transfers());
        if (damage==23 || damage==27) assert(!d.board.pulses);
        else if (damage==26) assert(d.board.pulses==N);
        else assert(d.board.pulses==1);
        failed();
        return;
    }
    if (damage && damage<=20 && damage!=18) {
        assert(!ready && !acquired && !out.ok() && !out.encode(receipt,id));
        assert(!ctl.session.framesRead() && !ctl.session.transfers());
        if (damage<=8) assert(!d.masters && !d.grants);
        failed();
        return;
    }
    if (!ready || !acquired) {
        std::fprintf(stderr,"baseline %u chronology %u serial %u timing %u raw invalid %u auth %u outputs %u state %x %x left %u\n",
            out.baseline(),out.chronology(),out.accounting(),out.timing.ok(),out.samplesInvalid(),out.sentAll(),out.outputs,out.edge.control.seen,out.edge.control.status,out.timing.left);
        for(unsigned j=0;j<N;++j) std::fprintf(stderr,"%u raw %u %u us %u %u dt %llu\n",j,out.quiet[2*j].raw/64,out.quiet[2*j+1].raw/64,out.quiet[2*j].us,out.quiet[2*j+1].us,(unsigned long long)((out.timing.events[4*j+1]-out.timing.events[4*j])&((1ull<<61)-1)));
        const auto &e=out.edge;
        const auto &r=e.control;
        std::fprintf(stderr,"%u slots damage %u error %u step %u f %x emitted %x latched %u done %u records %llu, raw %llu, status %x samples %u time %u polls %u\n",
              N,damage,unsigned(r.error),e.stage,r.flags,r.emitted,d.confirmations,out.doneUS,
              (unsigned long long)r.records,(unsigned long long)r.raw,r.status,out.sampled,r.elapsed,r.polls);
    }
    assert(acquired && ready && !ctl.bootstrap(lease,page,answer) && !lease.query(id,saved));
    assert(out.encode(receipt,id) && !std::memcmp(receipt,&page,sizeof receipt));
    assert(out.sampled==2*N && out.outputs==N+2 && !out.change.key && d.masters==1 && d.grants==1);
    assert(out.state14Slots==(N==16 && damage==18 ? 0x7fffu:0u));
    assert((unsigned(receipt[8])>>16)==out.state14Slots && d.reported14==out.state14Slots);
    auto wrong=out;
    wrong.edge.control.seen^=1u<<14;
    assert(!wrong.ok());
    wrong=out;
    wrong.state14Slots|=0x8000;
    assert(!wrong.ok());
    assert(out.timing.observed==N*32 && out.timing.left==8*(N+1) && out.timing.changed==4*N);
    assert((receipt[0]>>32)==marker && unsigned(receipt[2])==key);
    for (unsigned i=0;i<2*N;++i) {
        auto corrupt=out;
        corrupt.quiet[i].raw=0;
        assert(!corrupt.ok() && !corrupt.encode(receipt,id));
        corrupt=out; corrupt.quiet[i].us=out.doneUS;
        assert(!corrupt.ok());
        corrupt=out; corrupt.timing.events[2*i]^=1ull<<61;
        assert(!corrupt.ok());
    }
    const bool save=file && damage==18;
    if (save) file->write(reinterpret_cast<const char *>(receipt),sizeof receipt);
    unsigned steps=0;
    for (unsigned seq=1;seq<=Local::pages;++seq) {
#ifdef PXIE_TEST_PAGES
        FakePage<LocalSlotsWave> chassis;
        FakePage<LocalSlotsWave>::Page dma(&chassis);
#endif
        auto read=[&](auto &w) {
            assert(w.resuming==bool(steps) && !d.cmd && d.masters==1 && d.board.pulses==N);
            assert(w.slotSpan==2*PXIeCrossStride/N && w.slot<N && w.seek+w.limit<=w.slotSpan);
            if (++steps==(damage==21 ? 2u:damage==22 ? late:0u)) return false;
#ifdef PXIE_TEST_PAGES
            auto &bus=*chassis.bus;
#else
            auto hw=std::make_unique<LocalSlotsWave>();
            auto &bus=*hw;
#endif
            bus.extent=w.extent;
            bus.verifyBulkHead=w.limit==PXIeBulkWindowBytes;
            if (w.resuming) bus.reg(0x24800)=0x402;
#ifdef PXIE_TEST_PAGES
            assert(dma.read(w) && !bus.cmd && bus.completed==3 && w.qualified());
            assert(mock.buffers==3 && mock.commands==3 && mock.completes==chassis.issued*3);
            bus.~LocalSlotsWave();
            new (&bus) LocalSlotsWave{};
            memset(bus.data,0xa5,sizeof bus.data);
#else
            bus.initial=bus.payloadBytes=w.limit;
            bus.stride=w.slotSpan; bus.slot=w.slot; bus.seek=w.seek;
            assert(w.begin());
            Test probe(&bus,7,bus,bus,w.bus,&w);
            probe.run(true);
            assert(!bus.cmd && bus.completed==3 && w.qualified());
#endif
            return true;
        };
        assert(!lease.query(id,answer) && !lease.permits(PXIeInputPage));
        assert(!stranger->advance(lease,page,id,seq,answer,read));
        assert(!ctl.advance(lease,page,id+1,seq,answer,read) && !ctl.advance(lease,page,id,seq+1,answer,read));
        assert(!ctl.commit(lease,page,id,Local::pages+1,answer));
        if (!ctl.advance(lease,page,id,seq,answer,read)) {
            assert((damage==21 && steps==2) || (damage==22 && steps==late));
            failed();
            return;
        }
        assert(!std::memcmp(page.receipt,answer,sizeof answer) && answer[2]==seq && answer[9]==(seq==Local::pages));
        assert((answer[0]>>32)==(bulk ? PXIeSegmentBufferMarker:marker) && !answer[13] && !answer[14] && !answer[15]);
        if (save) file->write(reinterpret_cast<const char *>(&page),sizeof page);
    }
    assert(steps>=N*frames && steps<=N*(frames+3) && (damage!=18 || steps>N*frames));
    assert(ctl.session.framesRead()==N*frames && ctl.session.transfers()==steps);
    assert(!ctl.commit(lease,page,id,107,saved) && ctl.commit(lease,page,id,Local::pages+1,saved));
    assert(!ctl.commit(lease,page,id,Local::pages+1,saved) && saved[9]==PXIeFullCommitted);
    assert(!lease.repeatable() && !lease.permits(PXIeManualBegin) && !stranger->begin(lease,id,token));
    assert(lease.query(id,saved) && !std::memcmp(saved,receipt,sizeof saved));
    lease.target=2;
    assert(!lease.query(id,saved));
    std::fprintf(file==&std::cout ? stderr:stdout,"Local %u slots, %u event bytes, %u pages, %u physical reads\n",N,N*32,Local::pages,steps);
}

int main(int argc,char **argv) {
    const bool bulk=argc>=2 && !std::strcmp(argv[1],"--buffer");
    assert(argc==1 || argc==2 || (bulk && argc==3));
    std::ofstream output;
    std::ostream *file=nullptr;
    if (bulk && argc==3) {
        if (!std::strcmp(argv[2],"-")) file=&std::cout;
        else {output.open(argv[2],std::ios::binary);file=&output;}
    } else if (!bulk && argc==2) {
        output.open(argv[1],std::ios::binary);
        file=&output;
    }
    auto write=[&](const auto &t) {if (file) file->write(reinterpret_cast<const char *>(&t),sizeof t);};
    auto cal=terminatedBands(withBands(fixture()));
    auto chip=std::make_unique<Chip>();
    auto trim=exercise(*chip,cal,true);
    cal.elapsed=7011;
    uint64_t meta[16]{};
    cal.encode(meta,id);
    write(meta);write(cal.image);
    trim.encode(meta,id);write(meta);
    if (bulk) {
        const auto s=frontCheck(cal,1000,300);
        s.encode(meta,id);write(meta);
        for (const auto &f:s.frame) write(f.raw);
        for (unsigned n:{21u,22u,18u}) {
            test<4,true>(cal,s,n,file,pxieTomicManualKey(s.profile.key(),0,0,0,3));
            test<8,true>(cal,s,n,file,pxieTomicManualKey(s.profile.key(),0,0,0,2));
            test<16,true>(cal,s,n,file,pxieTomicManualKey(s.profile.key(),0,0,0,1));
        }
        assert(!file || file->good());
        return 0;
    }
    auto s=frontCheck(cal,1000,20);
    s.encode(meta,id);write(meta);
    for (const auto &f:s.frame) write(f.raw);
    for (unsigned n=0;n<=22;++n) {
        test<4>(cal,s,n,file,pxieTomicManualKey(s.profile.key(),-3,0,0,1));
        test<8>(cal,s,n,file,pxieTomicManualKey(s.profile.key(),0,3,0,2));
        test<16>(cal,s,n,file,pxieTomicManualKey(s.profile.key(),-3,0,0,1));
    }
    for (unsigned n:{23u,24u,25u,26u,27u,28u,30u})
        test<16>(cal,s,n,file,pxieTomicManualKey(s.profile.key(),0,3,0,2));
    test<4>(cal,s,29,file);
    test<8>(cal,s,29,file);
    std::puts("Local latch: 15 isolated state 14 observations, 9 aborts before DMA");
    if (file) assert(file->good());
    std::puts("Local slots: 4, 8 and 16, separate loads, single arm, split checks, 63 injected faults");
}
