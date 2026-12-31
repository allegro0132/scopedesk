#pragma once

// Fill the virtual device mapping at the readout strobe. The same
// CompletedPage and WindowObjects path as the driver must copy and check
// these words before the test can see a receipt.
struct DeepBus:WaveBus {
    void MemoryWrite32(unsigned bar,unsigned address,uint32_t value) {
        WaveBus::MemoryWrite32(bar,address,value);
        if (address!=0x21088 || value!=16 || fault) return;
        for (unsigned j=0;j<initial/8;++j) {
            const uint64_t n=j+seek/8;
            const uint64_t word=(n&1023)<<6|((n>>10)&1023)<<22|((n>>20)&1023)<<38|((n+17)&1023)<<54;
            pxie::putLE64(data[0]+8*j,word);
        }
    }
};

struct DeepAccess {
    using Backend=Pinned;
    DeepBus &bus;
    Pinned *&held;
    explicit DeepAccess(DeepBus *b,Pinned **p):bus(*b),held(*p) {}
    Pinned *&retained() {return held;}
    bool available() {return bus.online();}
    bool identify(Result &) {return !bus.cmd && !held;}
    Pinned *create() {return new Pinned{&bus};}
    template<class Wave,class View> void transfer(Wave &w,View &view) {
        Test t(&bus,7,bus,view,w.bus,&w);
        t.run(view.online());
    }
};

// Save the actual simulated wire receipts. Swift generates the payload
// separately from the absolute group index, so fixtures stay under 2 MiB.
static void deepFixture(std::ofstream &file,topaz::analog::deep::Reader reader,lr::Page &page) {
    namespace deep=topaz::analog::deep;
    page.contents[32]=reader.written;
    page.contents[33]=reader.center;
    file.write(reinterpret_cast<char *>(page.contents),34*8);
    for (unsigned i=0;i<=reader.pages;++i) {
        auto bus=std::make_unique<DeepBus>();
        auto w=std::make_unique<deep::Wave>();
        auto &d=*bus;
        d.initial=d.payloadBytes=deep::bytes;
        d.stride=reader.length;
        d.extent=deep::Wave::extent;
        d.input=0x31000000u+(i%256)*0x100000u;
        d.list=0x42000000u+i*0x8000u;
        d.head=0x59000000u-i*0x4000u;
        d.verifyBulkHead=true;
        d.seek=reader.seek();
        if (i) d.reg(0x24800)=0x402;
        Pinned *quarantine=nullptr;
        topaz::dma::CompletedPage<DeepAccess,16> input(&d,&quarantine);
        uint64_t reply[16]{};
        assert(reader.transfer(input,*w,456,page,reply) && !memcmp(reply,page.contents,16*8));
        assert(!quarantine && !d.cmd && d.stops==1 && d.issues==1 && d.grants==1);
        file.write(reinterpret_cast<char *>(page.contents),PXIeDeepHeaderWords*8);
    }
    assert(reader.ready());
    reader.receipt(page.contents,456,reader.next,0,0);
    file.write(reinterpret_cast<char *>(page.contents),16*8);
}

static void deepTests(const AnalogCal &cal,const analog::Sweep &s,std::ofstream *fixture=nullptr) {
    namespace deep=topaz::analog::deep;
    seekTests<deep::Wave>();
    const auto key=pxieInputSetpoint(1000,16,0,1,PXIeStampAPI);
    lr::Choice c{1,key,4,false,true,true,false,2};
    c.resident=true;
    assert(c.passiveInput() && c.valid() && c.depth().supports(1) && !c.depth().supports(2));
    for (unsigned i=0;i<8;++i) {
        auto bad=c;
        if (i==0) bad.io=pxieLiveIOKey(1,0,0,0,0);
        if (i==1) bad.quarter=5;
        if (i==2) bad.tiles=16;
        if (i==3) bad.divider=51;
        if (i==4) bad.dual=true;
        if (i==5) bad.test=true;
        if (i==6) bad.batch=false;
        if (i==7) bad.hold=false;
        assert(!bad.valid());
    }
    for (unsigned quarter:{1u,2u,3u}) {auto good=c;good.quarter=quarter;assert(good.passiveInput() && good.depth().valid());}
    for (unsigned place:{1u,250u,500u,750u,1001u}) for (unsigned quarter:{2u,4u}) {
        auto x=c;x.quarter=quarter;x.permille=place;
        assert(x.valid()==(quarter==4 && place==1));
    }
    for (auto groups:{0u,65536u,131073u,536870912u}) {
        auto bad=c; bad.residentGroups=groups;
        assert(!bad.valid());
    }
    // Twelve depths at 50%, then both ends and some free positions.
    static constexpr unsigned places[]={0,1,250,333,750,900,999,1000};
    for (unsigned run=0;run<15+2*8;++run) {
        const unsigned mode=run<4 ? run:0;
        c.residentGroups=run<4 ? 1u<<28:run<15 ? 1u<<(run+13):run%2 ? 1u<<17:1u<<20;
        place(c,run<15 ? 500:places[(run-15)/2]);
        lr::Journal book{};
        analog::sense::HeldFront front{};
        auto sweep=std::make_unique<lr::Sweep>();
        c.key=pxieInputSetpoint(1000,16,mode==1,1,PXIeStampAPI);
        assert(sweep->start(book,0,c) && sweep->choice.resident);
        auto bus=std::make_unique<RefBus>(s,c);
        auto &b=*bus;
        b.longMode=mode==3 ? 12:9;
        b.incoming=mode<2;
        sweep->acquire(&b,7,b,&b.board.available,&cal,nullptr,b,&b.stop,&front);
        assert(b.observedFill && b.board.armed==1 && !b.cmd && !b.board.pulses);
        assert(sweep->check(book) && sweep->hit()==b.incoming && sweep->result.cancelled==(mode==3));
        assert(!sweep->read([](auto &){assert(false);return false;}));
        assert(sweep->seal() && !sweep->seal());
        auto page=std::make_unique<lr::Page>();
        uint64_t reply[16]{};
        assert(sweep->finish(book,456,*page,reply) && book.pending);
        assert(front.active && front.release(&b,7,b,&b.board.available) && !front.active && !b.cmd);
        assert(reply[0]==lr::pair(PXIeDeepSignature,1) && reply[3]==(mode<2 ? c.residentGroups:0));
        deep::Reader reader;
        assert(reader.bind(*sweep,41)==b.incoming);
        if (!b.incoming) {
            assert(!b.grants && !b.masterStarts && !reader.ready());
            continue;
        }
        assert(reader.written>=reader.length && reader.written%64==0);
        {
            const auto at=reader.center-(reader.written-reader.length)/8,want=before(c)*1ull;
            assert(at+72>want && at<=want+8);
        }
        if ((!run || run==4 || run==8) && fixture) deepFixture(*fixture,reader,*page);
        assert(book.permits(PXIeDeepArm) && book.permits(PXIeDeepNext) && book.permits(PXIeDeepCommit));
        auto w=std::make_unique<deep::Wave>();
        for (unsigned i=0;i<=reader.pages;++i) {
            const auto token=lr::pair(i,1);
            assert(!reader.ready() && reader.accepts(token,book,41,false));
            assert(!reader.accepts(token,book,42,false) && !reader.accepts(token,book,41,true));
            assert(!reader.accepts(token+1,book,41,false) && !reader.accepts(lr::pair(i,2),book,41,false));
            const auto at=reader.seek();
            assert(!(at%128) && uint64_t(at)+deep::bytes<=reader.length);
            w->residentSpan=reader.length;
            w->seek=at;
            w->liveRefWindow=true;
            w->resuming=i!=0;
            assert(w->validSeek());
            if (i==2) {
                w->payload[0]^=64;
                assert(!reader.append(at,w->payload));
                w->payload[0]^=64;
            }
            if (i && reader.witnessAt>=reader.covered && reader.witnessAt<at+deep::bytes) {
                auto &changed=w->payload[(reader.witnessAt-at)/8];
                changed^=64;
                assert(!reader.append(at,w->payload));
                changed^=64;
            }
            assert(!reader.append(at+128,w->payload) && reader.append(at,w->payload));
            assert(!reader.accepts(token,book,41,false));
        }
        assert(reader.ready() && reader.covered==c.residentGroups*8u && reader.next==reader.pages+1 && reader.verified==1);
        assert(!reader.accepts(lr::pair(reader.pages+1,1),book,41,false));
        assert(reader.accepts(lr::pair(reader.pages+1,1),book,41,true));
        book.pending=false;
        assert(!reader.accepts(lr::pair(reader.pages+1,1),book,41,true));
        w->seek=reader.length-deep::bytes+128;
        assert(!w->validSeek());
    }
    puts("Deep Buffer: 12 ring depths from 1 MiB to 2 GiB, 8 trigger positions, multi-wrap, corrupt overlap/witness, timeout, cancel, stale tickets passed");
}
