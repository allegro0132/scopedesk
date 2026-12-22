// Feed an already checked, legacy local archive to the production
// Buffer window planner. The mock bus serves only bytes present in the
// original reads. Neither DMA evidence nor a new capture is produced.
#define PXIE_TEST_EIGHT 1
#include "wave_bus.hpp"
#include "../Driver/Tomic/TomicFullProtocol.hpp"
#include "../Driver/Tomic/TomicBuffer.hpp"
#include <cstdlib>
#include <memory>
#include <iostream>

#ifdef NDEBUG
#error Buffer replay requires assertions
#endif

namespace fr = topaz::analog::fullRate;
using Reader = fr::BufferReader;
struct Segment {
    uint64_t base=0;
    std::vector<uint8_t> data;
};
struct ReplayBus final : WaveBus {
    const Segment *segment=nullptr;
    void MemoryWrite32(unsigned bar,unsigned addr,uint32_t value) {
        WaveBus::MemoryWrite32(bar,addr,value);
        if (addr!=0x21088 || value!=16 || fault) return;
        assert(segment && stride && seek<stride);
        const uint64_t start=(stride+seek-segment->base%stride)%stride;
        assert(start+initial<=segment->data.size());
        std::memcpy(data[0],segment->data.data()+start,initial);
    }
};

static void input(void *p,size_t size) {
    if (!std::cin.read(static_cast<char *>(p),size)) std::abort();
}

template<unsigned N>
static void replay() {
    using Windows=fr::BufferSlots<N>;
    uint64_t events[4*N]{};
    input(events,sizeof events);
    Windows reader;
    if constexpr (N==2) assert(reader.beginReceiver(events,8));
    else {
        fr::Segmented<N,false> sealed;
        assert(sealed.parse(events,4*N) && reader.beginSegments(sealed));
    }
    auto page=std::make_unique<typename Windows::Page>();
    Segment segment;
    std::vector<uint64_t> seeks;
    auto transport=[&](auto &wave) {
        auto bus=std::make_unique<ReplayBus>();
        assert(wave.slot<N);
        bus->segment=&segment;
        seeks.push_back(uint64_t(wave.seek)|(uint64_t(wave.limit)<<32));
        bus->initial=bus->payloadBytes=wave.limit;
        bus->extent=wave.extent;
        bus->verifyBulkHead=wave.limit==Windows::payload;
        bus->stride=wave.slotSpan;
        bus->slot=wave.slot;
        bus->seek=wave.seek;
        if (wave.resuming) bus->reg(0x24800)=0x402;
        assert(wave.begin());
        Test probe(bus.get(),7,*bus,*bus,wave.bus,&wave);
        probe.run(true);
        assert(!bus->cmd && bus->completed==3 && wave.qualified());
        return true;
    };
    for (unsigned slot=0;slot<N;++slot) {
        input(&segment.base,sizeof segment.base);
        assert(segment.base%128==0);
        uint32_t bytes=fr::bytes+128;
        if constexpr (N!=2) input(&bytes,sizeof bytes);
        assert(bytes>=fr::bytes+128 && bytes<=fr::bytes+128+2*fr::longSize);
        segment.data.resize(bytes);
        input(segment.data.data(),bytes);
        seeks.clear();
        unsigned retained=0;
        for (unsigned local=0;local<Windows::perSlot;++local) {
            fr::Controller::WaveBuffers<N,Windows> scratch;
            auto get=[&](auto *tag,unsigned index,unsigned seek,bool resume) {
                assert(index==slot);
                return scratch.read(tag,index,seek,resume,transport);
            };
            const unsigned i=Windows::perSlot*slot+local;
            assert(reader.next(i,*page,get));
            for (unsigned j=0;j<page->receipt[3];) {
                const auto *h=page->transfers[j].header;
                const unsigned size=h[5]>>32, skip=uint32_t(h[6]), keep=h[6]>>32;
                assert(h[4]>=segment.base && h[4]-segment.base+size<=segment.data.size());
                const unsigned parts=h[3]>>32;
                assert(parts>=1 && parts<=2 && j+parts<=page->receipt[3]);
                std::vector<char> data;
                for (unsigned k=0;k<parts;++k,++j) {
                    const auto &record=page->transfers[j];
                    auto *v=record.header;
                    assert(v[4]==h[4] && unsigned(v[3])==k && v[5]>>32==size);
                    const unsigned seek=uint32_t(v[5]);
                    const unsigned offset=(Windows::span+seek-segment.base%Windows::span)%Windows::span;
                    const auto *p=reinterpret_cast<const char *>(page.get())+PXIePairProofBytes+j*sizeof(page->transfers[0]);
                    assert(offset+size<=bytes && !std::memcmp(p,segment.data.data()+offset,size));
                    const unsigned left=parts==2 && !k ? size-(Windows::span-h[4]%Windows::span):0;
                    const unsigned amount=parts==2 && k ? size-data.size():size-left;
                    data.insert(data.end(),p+left,p+left+amount);
                }
                assert(data.size()==size && !std::memcmp(data.data(),segment.data.data()+(h[4]-segment.base),size));
                if (local) {
                    assert(keep && skip<size && keep<=size-skip);
                    retained+=keep;
                    assert(std::cout.write(data.data()+skip,keep));
                } else assert(size==Windows::Witness::limit);
            }
        }
        assert(retained==fr::bytes);
        if constexpr (N!=2) {
            const unsigned length=seeks.size();
            assert(length>=60 && length<=63);
            assert(std::cout.write(reinterpret_cast<const char *>(&length),4));
            assert(std::cout.write(reinterpret_cast<const char *>(seeks.data()),8*length));
        }
        assert(std::cout.flush());
    }
    assert(reader.complete() && std::cin.peek()==std::char_traits<char>::eof());
}

int main(int argc,char **argv) {
    if (argc==1) replay<2>();
    else if (argc==2 && !std::strcmp(argv[1],"4")) replay<4>();
    else if (argc==2 && !std::strcmp(argv[1],"8")) replay<8>();
    else if (argc==2 && !std::strcmp(argv[1],"16")) replay<16>();
    else return 2;
}
