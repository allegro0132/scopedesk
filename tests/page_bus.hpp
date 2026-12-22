#pragma once
// One virtual PCI provider for a single, sealed page. Guard every physical
// transfer independently, including the two possible anchor reads.
#include "../Driver/DMA/DMAWindowObjects.hpp"
#define PXIE_FAKE_DMA_OBJECTS 1
#include "../Driver/DMA/DriverKitDMA.hpp"

template<class Bus>
struct FakePage {
    std::unique_ptr<Bus> bus=std::make_unique<Bus>();
    MapBackend *quarantine=nullptr;
    unsigned opens=0,closes=0,checks=0,issued=0;
    bool valid=true;
    FakePage() {mock={};mock.bus=bus.get();}
    ~FakePage() {
        assert(checks ? opens==1 && closes==1 : !opens && !closes);
        if (quarantine) {
            assert(!mock.freed);
            mock.detached=true;
            delete quarantine;
        }
        assert(mock.freed==mock.commands+mock.buffers);
    }

    struct Access {
        using Backend=MapBackend;
        FakePage &c;
        explicit Access(FakePage *p):c(*p) {}
        ~Access() {
            assert(c.quarantine || (!mock.active && mock.freed==mock.commands+mock.buffers));
            if (c.opens) ++c.closes;
        }
        Backend *&retained() {return c.quarantine;}
        bool available() const {return mock.online;}
        bool identify(Result &) {
            if (!c.checks) ++c.opens;
            ++c.checks;
            return c.valid;
        }
        Backend *create() {
            assert(c.issued==0 && !c.quarantine);
            return new Backend(nullptr,&mock.online);
        }
        template<class Wave,class View>
        void transfer(Wave &w,View &view) {
            assert(c.checks==c.issued+1 && c.opens==1 && !c.closes && !c.quarantine);
            auto &bus=*c.bus;
            const auto i=c.issued++;
            bus.initial=bus.payloadBytes=w.limit;
            bus.stride=w.slotSpan;
            bus.seek=w.seek;
            bus.slot=w.slot;
            bus.input=0x31000000u+i*0x10000u;
            bus.list=0x42000000u+i*0x8000u;
            bus.head=0x59000000u-i*0x4000u;
            mock.turn=i;
            Test test(&bus,7,bus,view,w.bus,&w);
            test.run(view.online());
        }
    };

    using Page=CompletedPage<Access,16>;
};
