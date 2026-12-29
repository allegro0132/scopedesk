// Real MapBackend and link machine, test-only facsimiles of the four
// DriverKit calls, and a virtual PCI device. Never link DriverKit here.
#include "stream_bus.hpp"
#include "../Driver/DMA/DMAWindowObjects.hpp"
#define PXIE_FAKE_DMA_OBJECTS 1
#include "../Driver/DMA/DriverKitDMA.hpp"

using Objects=WindowObjects<MapBackend>;
template<class Block>
struct ReadScenario {
    Objects pool;
    MapBackend *held=nullptr;
    std::unique_ptr<Window> bus=std::make_unique<Window>();
    Block previous{};
    ReadScenario() {mock={}; mock.bus=bus.get();}
    ~ReadScenario() {
        if (held) {
            assert(!mock.freed);
            mock.detached=true; // end of the simulated binding
            delete held;
        }
    }

    void read(Block &b,bool expect=true) {
        auto &w=b.wave;
        const auto i=pool.closed();
        w.streamBlock=i;
        w.activeWindow=true;
        w.resuming=i!=0;
        w.seek=i*w.blockBytes;
        bus->verifyDoubleHead=w.doubleWindow;
        assert(w.begin());
        bus->initial=bus->payloadBytes=w.limit;
        bus->stride=PXIeRingStride;
        bus->seek=w.seek;
        // Reuse CPU buffers, but return different IOVAs for every window.
        // LinkBus independently checks the fresh payload and tail pointers
        // and the head address before it permits the transfer.
        bus->input=0x31000000u+i*0x10000u;
        bus->list=0x42000000u+i*0x8000u;
        bus->head=0x59000000u-i*0x4000u;
        mock.turn=i;
        pool.read(w,held,[](){return new MapBackend(nullptr,&mock.online);},
                  [&](auto &window) {
            Test test(bus.get(),7,*bus,window,w.bus,&w);
            test.run(!held && window.online());
        });
        if (!expect) {
            if (w.ok()) fprintf(stderr,"unexpected success at %u, API fail=%u direction=%u invalid=%u overlap=%u corruption=%u transfer=%u\n",i,mock.fail,bus->direction,bus->invalid,bus->overlap,bus->corrupt,bus->fault);
            assert(!w.ok() && pool.closed()==i && w.bus.finished && !mock.freed);
            assert(bool(held)==bool((w.bus.flags&retained) || mock.active));
            return;
        }
        assert(w.ok() && b.dataOK(i,false) && !held && !mock.active && !mock.freed);
        assert(!bus->cmd && !bus->installed && bus->stoppedOnce && bus->grants==1 && bus->issues==1);
        assert(bus->prepared==3 && bus->completed==3 && pool.closed()==i+1);
        assert(mock.buffers==3 && mock.commands==3 && mock.addresses==(i+1)*3);
        assert(mock.prepares==mock.completes && mock.prepares==3*(i+1));
        if (i) assert(b.follows(previous));
        previous=b;
        *bus=Window{};
        // Force every new list, payload canary and link padding byte to be rewritten.
        memset(bus->data,0xa5,sizeof bus->data);
    }

    void pass() {Block b{};read(b);}
    void fail() {
        Block b{};
        read(b,false);
        auto attempts=mock.attempt;
        auto io=bus->io;
        Block next{};
        read(next,false);
        assert(attempts==mock.attempt && bus->io==io);
    }
};

static void released() {assert(mock.freed==mock.buffers+mock.commands);}
template<class Block>
void check(unsigned count) {
    using Scenario=ReadScenario<Block>;
    static_assert(PXIeStreamNormalADC);
    assert(Objects::eligible(true,PXIeRingOne,1000));
    assert(!Objects::eligible(false,PXIeRingOne,1000));
    assert(!Objects::eligible(true,PXIeRingOne,0x8d03e8));
    assert(Objects::eligible(true,PXIeRingDoubleOne,1000));
    assert(!Objects::eligible(false,PXIeRingDoubleOne,1000) && !Objects::eligible(true,PXIeRingDoubleOne,10000));
    for (unsigned i=0;i<=PXIeRingLast;++i) if (i!=PXIeRingOne && i!=PXIeRingDoubleOne) assert(Objects::eligible(true,i,1000)==bool(PXIeBulkMethod(i)));
    {
        Scenario s;
        for (unsigned i=0;i<count;++i) s.pass();
        assert(s.pool.closed()==count && mock.prepares==3*count && mock.completes==3*count);
        if (count==652) s.fail();
        else {
            Block b;
            b.wave.activeWindow=b.wave.resuming=true;
            b.wave.streamBlock=count;
            b.wave.seek=count*61440;
            assert(count==326 && !b.wave.begin());
        }
    }
    released();
    // Each create, length, address, command, prepare and complete call on
    // the initial window, then each of the nine calls on a reused set.
    for (unsigned fail=1;fail<=27;++fail) {
        {
            Scenario s;
            mock.fail=fail;
            if (fail>18) s.pass();
            s.fail();
            assert(bool(s.held)==((fail>15 && fail<=18) || fail>24));
        }
        released();
    }
    for (unsigned which=0;which<10;++which) for (unsigned i=1;i<=3;++i) {
        {
            Scenario s;
            s.pass();
            switch (which) {
                case 0:mock.shortAddress=i;break;
                case 1:mock.differentAddress=i;break;
                case 2:mock.segmentFault=i;break;
                case 3:mock.shortSegment=i;break;
                case 4:s.bus->direction=i;break;
                case 5:s.bus->invalid=i;break;
                case 6:s.bus->invalid=i+4;break;
                case 7:s.bus->corrupt=i;break;
                case 8:s.bus->overlap=i+1;break; // 2 / 3 alias pages, 4 misaligns the head
                case 9:s.bus->fault=(i==1 ? 1:i==2 ? 20:21);break;
            }
            s.fail();
        }
        released();
    }
    {
        Scenario s;
        s.pass();
        mock.online=0;
        s.fail();
        assert(mock.attempt==18 && !s.held && !s.bus->io);
    }
    released();
    {
        Scenario s;
        s.pass();
        s.bus->hung=true;
        s.fail();
        assert(s.held && mock.active && mock.freed==0);
    }
    released();
}
// A Live REF stamp transfer maps three 16 KiB objects on every arm.
// Exercise the real DriverKit adapter with the fake descriptor interfaces.
static void stampReuse() {
    for (unsigned damage=0;damage<=14;++damage) {
        mock={};
        auto bus=std::make_unique<WaveBus>();
        mock.bus=bus.get();
        MapBackend *held=nullptr;
        {
            WindowObjects<MapBackend,0,page> pool;
            for (unsigned i=0;i<2;++i) {
                *bus=WaveBus{};
                bus->extent=page;
                bus->input=0x31000000u+i*0x10000u;
                bus->list=0x42000000u+i*0x8000u;
                bus->head=0x59000000u-i*0x4000u;
                mock.turn=i;
                if (i) {
                    if (damage>=1 && damage<=9) mock.fail=mock.attempt+damage;
                    if (damage==10) mock.segmentFault=1;
                    if (damage==11) mock.differentAddress=2;
                    if (damage==12) mock.shortAddress=1;
                    if (damage==13) mock.shortSegment=1;
                    if (damage==14) bus->corrupt=2;
                }
                Result r{};
                const bool ok=pool.reference(r,held,[](){return new MapBackend(nullptr,&mock.online);},
                    [&](auto &window) {
                        Pages pages;
                        r.attempted=r.wide=true;
                        if (pages.prepare(window,r)) assert(pages.iova(0)==bus->input);
                        pages.release(window,r);
                        r.flags|=restored;
                        r.finished=true;
                    },[&](){return r.fault==Fault::none && (r.flags&intact);});
                assert(ok==(!i || !damage));
                assert(bool(held)==bool(mock.active) && !mock.freed);
                if (!ok) {
                    Result again{};
                    assert(!pool.reference(again,held,[]()->MapBackend* {assert(false);return nullptr;},
                                          [](auto &){assert(false);},[](){return true;}));
                }
            }
            assert(pool.closed()==(damage?1u:2u) && mock.commands==3 && mock.buffers==3);
            if (!damage) assert(mock.prepares==6 && mock.completes==6);
            pool.endLease();
            assert(!pool.closed());
        }
        if (held) {
            assert(damage>=7 && damage<=9 && !mock.freed);
            mock.detached=true;
            delete held;
        }
        assert(mock.freed==6);
    }
    puts("Live REF empty timestamp objects: fresh mappings, 14 faults and quarantine passed");
}
int main() {
    stampReuse();
    check<topaz::stream::RingBlock>(652);
    check<topaz::stream::DoubleBlock>(326);
    for (unsigned i=0;i<326;++i) {
        DoubleWave wave{};
        wave.activeWindow=true;
        wave.streamBlock=i;
        wave.resuming=i!=0;
        wave.seek=i*61440;
        assert(wave.validSeek() && wave.limit==61696 && wave.extent==65536);
        wave.resuming=!wave.resuming;
        assert(!wave.validSeek());
        wave.resuming=i!=0;
        wave.seek+=30720;
        assert(!wave.validSeek());
        wave.seek-=30720;
        wave.circular=true;
        assert(!wave.validSeek());
    }
    puts("Window objects: 652 normal and 326 double windows, 2934 device addresses and completions, guarded shutdown");
}
