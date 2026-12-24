#include "passive_bus.hpp"
#include <fstream>
#include <string>

static void generate(unsigned key,unsigned mv,uint64_t id,bool wrap,std::ofstream &file,unsigned broken=0) {
    auto cal=tableFixture();
    cal.elapsed=7011;
    auto sweep=frontCheck(cal,mv);
    const auto emit=[&](const auto &t) {
        if (!broken) file.write(reinterpret_cast<const char *>(&t),sizeof t);
    };
    uint64_t meta[16]{};
    cal.encode(meta,id);
    emit(meta);
    emit(cal.image);
    sweep.encode(meta,id);
    emit(meta);
    for (auto &f:sweep.frame) emit(f.raw);
    PassiveEvents bus(mv,key);
    bus.wrapped=wrap;
    bus.late=wrap?55:0;
    auto session=std::make_unique<passive::Session>();
    if (broken) {
        bus.afterLive((1ull<<34)+PXIeBulkWindowBytes);
        session->afterLive(bus.liveCursor);
    }
    auto batch=std::make_unique<passive::Batch>();
    auto page=std::make_unique<fast::Page>();
    uint64_t header[passive::words]{};
    const auto &out=session->outcome();
    assert(!out.encode(header,id) && !batch->bind(*session,id));
    assert(session->acquire(&bus,7,bus,&bus.board.available,&cal,&sweep,key,bus,
        [&](auto *pool,const auto &r){ assert(pool==&bus && !bus.cmd && r.completed==3); }));
    assert(out.encode(header,id) && !out.encode(nullptr,id) && !out.encode(header,0));
    emit(header);
    const auto &edge=session->report();
    fast::Pair records;
    assert(records.parse(out.timing.events,out.timing.changed,edge.bounds));
    assert(!batch->bind(*session,0) && batch->bind(*session,id) && !batch->bind(*session,id));
    AnalogAnchorWave shortWave;
    DepthWave longWave;
    unsigned calls=0;
    auto get=[&](auto tag,unsigned slot,unsigned seek,bool resume) -> decltype(tag) {
        using W=std::remove_const_t<std::remove_pointer_t<decltype(tag)>>;
        W *w;
        if constexpr (std::is_same_v<W,AnalogAnchorWave>) w=&shortWave;
        else w=&longWave;
        assert(!bus.cmd && slot<2 && seek%128==0 && resume==(broken || calls!=0));
        if (++calls==broken) return nullptr;
        *w={};
        w->slot=slot; w->seek=seek; w->resuming=resume;
        PassiveWave data;
        data.second=bool(edge.channel);
        data.rising=edge.rising;
        data.center=records.record[slot].first+fast::pre;
        data.initial=data.payloadBytes=W::limit;
        data.stride=W::slotSpan;
        data.slot=slot;
        data.seek=seek;
        if (resume) data.reg(0x24800)=0x402;
        assert(w->begin());
        Test read(&data,7,data,data,w->bus,w);
        read.run(true);
        assert(w->qualified() && !data.cmd && data.completed==3 && data.stoppedOnce);
        return w;
    };
    for (unsigned seq=1;seq<=fast::Page::total;++seq) {
        auto before=calls;
        assert(!batch->accepted() && !batch->commit(id,seq));
        assert(!batch->next(id+1,seq,*page,get) && !batch->next(id,seq+1,*page,get));
        assert(calls==before);
        if (!batch->next(id,seq,*page,get)) {
            assert(broken && calls==broken && batch->aborted() && !batch->accepted());
            const auto *bytes=reinterpret_cast<const uint8_t *>(page.get());
            for (unsigned i=0;i<sizeof *page;++i) assert(!bytes[i]);
            assert(!batch->next(id,seq,*page,get) && !batch->commit(id,seq) && calls==broken);
            return;
        }
        assert(page->receipt[0]==header[0] && page->receipt[1]==id &&
               page->receipt[2]==seq && page->receipt[12]==key);
        emit(*page);
        assert(!batch->next(id,seq,*page,get));
    }
    assert(!broken && file.good() && !batch->accepted() && session->complete());
    assert(!batch->commit(id+1,fast::Page::total+1) && !batch->commit(id,fast::Page::total));
    assert(batch->commit(id,fast::Page::total+1) && !batch->commit(id,fast::Page::total+1));
    assert(batch->accepted() && !batch->aborted() && batch->delivered()==fast::Page::total);
}
int main(int argc,char **argv) {
    assert(argc==2);
    std::string base(argv[1]);
    for (unsigned i:{0,1}) {
        std::ofstream output(base+(i?"/B.bin":"/A.bin"),std::ios::binary);
        assert(output);
        if (!i) {
            generate(9,10000,456,true,output,2);
            generate(9,10000,456,true,output,14);
        }
        generate(i?12:9,10000,456+i,!i,output);
    }
    std::puts("Passive pages: 212 receipts, two failed batches erased, stale and mixed requests denied");
}
