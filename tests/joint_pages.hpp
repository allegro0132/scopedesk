#pragma once
#include "listener_bus.hpp"
#include "band_fixture.hpp"
#include "passive_bus.hpp"
#include "../Driver/Tomic/TomicPairedSession.hpp"
#ifdef PXIE_TEST_BUFFER_TRACE
#include "../Driver/Tomic/TomicBufferTrace.hpp"
#endif
#include <fstream>
#include <cstring>
#include <cstdlib>
#ifdef PXIE_TEST_MODULE_TRACE
#include <cmath>
#endif

struct TraceBus : WaveBus {
#ifdef PXIE_TEST_BUFFER_TRACE
    // A short burst of interior counts before the full status sweep.
    void MemoryRead32(unsigned b,unsigned a,uint32_t *v) {
        WaveBus::MemoryRead32(b,a,v);
        if (issues && !stoppedOnce && a==0x21a0 && ++readsTTC<=6) *v=readsTTC*2048;
        if (issues && !stoppedOnce && a==0x24810 && readsTTC<=6) *v=initial-readsTTC*2048;
    }
#endif
    bool source=false,move=false,rising=true;
#ifdef PXIE_TEST_MODULE_TRACE
    double skew=0;
#endif
    unsigned channel=0;
    uint32_t center=0;
    void MemoryWrite32(unsigned bar,unsigned address,uint32_t value) {
        WaveBus::MemoryWrite32(bar,address,value);
        if (address!=0x21088 || value!=16 || fault) return;
        const unsigned span=stride/8;
        for (unsigned j=0;j<initial/8;++j) {
            const unsigned n=j+seek/8;
            const bool after=((n-center)&(span-1))<span/2;
            for (unsigned k=0;k<4;++k) {
                const int delta=(source && k/2==channel) || move ? (after==rising ? 120:-120):0;
                int x=delta+int((n+5*k)%13)-6;
#ifdef PXIE_TEST_MODULE_TRACE
                // Known common broadband component outside the local edge.
                // Align coordinates to the captured reference, independent
                // of each instrument's circular buffer start address.
                const int offset=int((n-center+span/2)&(span-1))-int(span/2);
                if ((source ? k/2==channel:k/2==0) && std::abs(offset)>32768) {
                    const double t=2*offset+int(k&1)-skew;
                    x=delta+int(std::lround(52*std::sin(t*0.1129)+43*std::cos(t*0.2513)
                          +29*std::cos(t*0.7037)+39*std::sin(t*0.8323)));
                } else if (std::abs(offset)>32768) {
                    // A different input carries one shared tone. Each board
                    // has its own ADC pair gain, skew and offset. Calculate
                    // the analog values analytically before quantization.
                    const double sign=(k&1)?1:-1;
                    const double pairPS=source ? 16:(skew>0 ? -26:38);
                    const double gain=std::sqrt(source ? 1.08:(skew>0 ? 0.94:1.03));
                    const double dc=sign*(source ? 3:(skew>0 ? -2:5));
                    const double t=2*offset+int(k&1)-skew+sign*pairPS/800.0;
                    x=int(std::lround(dc+146*(sign>0 ? gain:1/gain)*
                        std::sin(6.283185307179586*99.997e6*t/2.5e9)));
                }
#endif
                const uint16_t word=uint16_t(unsigned(x)<<6);
                data[0][j*8+k*2]=uint8_t(word);
                data[0][j*8+k*2+1]=uint8_t(word>>8);
            }
        }
    }
};

template<class Controller,class Locations>
static void readSlots(Controller &session,fast::Phase &phase,const Locations &locations,
                      std::ofstream *file,unsigned failAt=0,bool signal=false) {
    constexpr unsigned slots=Controller::pageCount/fast::Page::perSlot;
    static_assert(slots==2 || slots==4 || slots==8 || slots==16);
    constexpr unsigned words=slots==16 ? unsigned(PXIeJointInputSixteenWords):
        slots==8 ? unsigned(PXIeJointInputEightWords):slots==4 ? unsigned(PXIeJointFourWords):co::words;
    const auto id=session.entry;
    uint64_t receipt[16]{};
    auto page=std::make_unique<fast::Page>();
#ifdef PXIE_TEST_JOINT_BLOCKS
    constexpr bool blocks=true;
#else
    constexpr bool blocks=false;
#endif
    assert(session.bootstrap(phase,*page,receipt,blocks));
    assert(receipt[0]==topaz::dma::pair(PXIeStampAPI,session.endpoint.natural?topaz::record::timedMarker(session.endpoint.holdoff.tag(session.endpoint.origin.marker(topaz::analog::jointInput::success(slots))),session.endpoint.window):co::marker) && receipt[1]==id &&
           receipt[2]==(session.endpoint.sender ? 2u:3u) && receipt[3]==words);
    const auto origin=session.endpoint.origin;
    assert(receipt[5]==origin.lead() && receipt[6]==origin.trail() && receipt[7]==origin.before());
    assert(receipt[7]+receipt[8]==topaz::record::Origin::groups);
    const auto format=receipt[0];
    assert(!std::memcmp(receipt,page.get(),sizeof receipt));
    if (file) file->write(reinterpret_cast<const char *>(page.get()),8*words);
    unsigned calls=0;
#ifdef PXIE_TEST_BUFFER_TRACE
    fast::BufferTrace trace{};
#endif
    auto transfer=[&](auto &request) {
        auto *w=&request;
        using W=std::remove_pointer_t<decltype(w)>;
        ++calls;
        if (calls==failAt) return false;
        auto bus=std::make_unique<TraceBus>();
        auto &d=*bus;
        d.extent=W::extent;
        d.verifyBulkHead=W::bulkWindow;
        d.source=session.endpoint.sender;
        w->traceBuffer=blocks;
#ifdef PXIE_TEST_BUFFER_TRACE
        d.time=calls*100000ull+(d.source ? 0:5);
        w->traceBuffer=true;
        if (calls==(blocks ? 2u:171u)) d.confirmStatus=0x53;
#endif
#ifdef PXIE_TEST_MODULE_TRACE
        d.skew=d.source ? 0:(id==458 ? -3.625:2.375);
#endif
        d.channel=session.endpoint.edge.channel;
        d.rising=session.endpoint.edge.rising;
        d.move=signal || (session.endpoint.natural && !d.source);
        if constexpr (slots==2) d.center=(locations.record[w->slot].first+origin.before())%(W::slotSpan/8);
        else d.center=(locations.at(w->slot)->first+origin.before())%(W::slotSpan/8);
        d.initial=d.payloadBytes=W::limit;
        d.stride=W::slotSpan;
        d.slot=w->slot;
        d.seek=w->seek;
        assert(w->resuming==(calls>1));
        if (w->resuming) d.reg(0x24800)=0x402;
        assert(w->begin());
        Test rx(&d,7,d,d,w->bus,w);
        rx.run(true);
#ifdef PXIE_TEST_BUFFER_TRACE
        assert(w->deferred53==(calls==(blocks ? 2u:171u)) && trace.append(*w));
#endif
        return w->qualified() && !d.cmd && d.stoppedOnce;
    };
    const uint64_t final=Controller::pageCount+1;
    for (unsigned seq=1;seq<final;++seq) {
        auto next=[&](uint64_t device,unsigned n) {
            return session.advance(phase,*page,device,n,receipt,transfer);
        };
        const auto previous=calls;
        assert(!session.commit(phase,*page,id,final,receipt));
        assert(!next(id,seq-1) && !next(id,seq+1) && !next(id+1,seq) && previous==calls);
        if (!next(id,seq)) {
            assert(((failAt && failAt==calls) || (signal && seq==fast::Page::perSlot)) &&
                   phase==fast::Phase::fault && session.pages.aborted());
            assert(!next(id,seq) && !session.commit(phase,*page,id,final,receipt));
            const auto *raw=reinterpret_cast<const uint8_t *>(page.get());
            for (unsigned i=0;i<sizeof(*page);++i) assert(!raw[i]);
            return;
        }
        assert(receipt[0]==format && !std::memcmp(page->receipt,receipt,sizeof receipt));
        assert(receipt[15]==(blocks ? uint64_t(PXIeJointBlocksTag):0u));
        if (file) file->write(reinterpret_cast<const char *>(page.get()),sizeof(*page));
#ifdef PXIE_TEST_BUFFER_TRACE
        assert(!trace.publish(*page,id+1,seq) && !trace.publish(*page,id,seq-1));
        assert(trace.publish(*page,id,seq) && !trace.publish(*page,id,seq));
        if (file) file->write(reinterpret_cast<const char *>(&trace),sizeof trace);
        trace.clear();
#endif
    }
    assert(!failAt && !signal && session.endpoint.complete() && session.pages.delivered()==Controller::pageCount);
    if (blocks) assert(session.endpoint.framesRead()==slots*60 && calls>=60*slots && calls<=63*slots);
    assert(!session.commit(phase,*page,id+1,final,receipt) && !session.commit(phase,*page,id,final-1,receipt));
    assert(session.commit(phase,*page,id,final,receipt) && phase==fast::Phase::committed);
    assert(!session.commit(phase,*page,id,final,receipt));
    assert(receipt[0]==format && receipt[9]==2 && receipt[5]==calls && receipt[6]==slots*fast::bytes);
    if (file) file->write(reinterpret_cast<const char *>(receipt),sizeof receipt);
    std::cout<<"Card "<<id<<" "<<calls<<" physical reads, "<<session.endpoint.framesRead()<<" windows\n";
}

