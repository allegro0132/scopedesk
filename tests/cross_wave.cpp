#include "wave_bus.hpp"
#include "../Driver/Trigger/CrossIndex.hpp"

// Separate slot geometry for common PXI reference captures. Only the
// event decoder can supply a seek. Never accept geometry in an RPC.
void fixture() {
    for (unsigned card=0;card<2;++card) for (unsigned slot=0;slot<2;++slot) {
        WaveBus bus;
        bus.slot=slot;
        bus.stride=PXIeCrossStride;
        bus.seek=slot ? 89591808 : 95991808;
        if (slot) bus.reg(0x24800)=0x402;
        CrossWave w;
        w.slot=slot;
        w.seek=bus.seek;
        assert(w.begin());
        Test t(&bus,7,bus,bus,w.bus,&w);
        t.run(true);
        assert(w.ok());
        // Distinct test data for each slot and board, without touching DMA.
        for (unsigned k=0;k<CrossWave::words;++k) {
            w.payload[k]=0;
            for (unsigned j=0;j<4;++j)
                w.payload[k]|=uint64_t((k*13+j*17+slot*31+card*41)%1024)<<(16*j+6);
        }
        assert(w.qualified());
        uint64_t values[2][16]{};
        w.meta(values[0]);w.details(values[1]);
        for (const auto &line:values) for (unsigned j=0;j<16;++j)
            printf("%llu%s",(unsigned long long)line[j],j==15?"\n":" ");
        for (unsigned j=0;j<CrossWave::words;++j)
            printf("%llu%s",(unsigned long long)w.payload[j],j+1==CrossWave::words?"\n":" ");
    }
}
int main(int argc,char **argv) {
    if (argc==2 && !strcmp(argv[1],"--fixture")) {fixture();return 0;}
    static_assert(CrossWave::slotSpan==268435456 && CrossWave::limit==16640);
    static_assert(Wave::slotSpan==262144 && StreamWave::limit==30976);
    unsigned tested=0,selectors=0;
    for (uint64_t local=0;local<65536;++local) {
        uint32_t slot=4,op=0;
        bool ok=CrossWave::select(local,slot,op);
        assert(ok==(local<512 && ((local%256>=34 && local%256<=36) ||
                (local%256>=64 && local%256<=193))));
        if (ok) {++selectors;assert(slot==local/256 && op==local%256);}
    }
    assert(selectors==266);
    for (auto bad:{1u,64u,127u,268435456u-16512,268435456u,UINT32_MAX}) {
        CrossWave w;
        w.seek=bad;
        assert(!w.begin());
    }
    for(unsigned j=0;j<4;++j) {
        CrossWave invalid;
        invalid.resuming=j==0;
        invalid.activeWindow=j==1;
        invalid.streamBlock=j==2;
        invalid.slot=j==3?2:0;
        assert(!invalid.begin());
    }
    for (unsigned n=0;n<2;++n) for (auto seek:{0u,128u,67840u,135936u,262144u,65535u*128,65536u*128,95991808u,268435456u-16640}) {
        for (unsigned i=0;i<=24;++i) {
            WaveBus bus;
            bus.slot=n; bus.stride=PXIeCrossStride; bus.seek=seek; bus.fault=i;
            if (n) bus.reg(0x24800)=0x402;
            CrossWave w;
            w.slot=n;w.seek=seek;
            assert(w.begin() && !w.begin());
            Test t(&bus,7,bus,bus,w.bus,&w);
            t.run(true);
            const auto ops=bus.io+bus.writes;
            t.run(true);
            ++tested;
            assert(bus.io+bus.writes==ops && w.bus.finished && !bus.cmd && bus.issues<=1 &&
                   bus.grants<=1 && bus.starts<=1 && bus.stops<=1);
            assert(!w.ok() || (!i && w.bus.count==16640 && w.bus.writes==81));
            if (!i) {
                assert(w.ok() && !w.qualified() && bus.completed==3 && bus.stoppedOnce && bus.seeks==3);
                uint64_t details[16]{};
                w.details(details);
                assert(details[0]>>32==(1u|(n<<8)|((seek/128)<<9)));
                for (unsigned k=0;k<CrossWave::words;++k) w.payload[k]=(k%511+1ull)<<6;
                assert(w.qualified());
            }
        }
    }
    printf("Routed waves: %u transfers and %u selectors, independent 256 MiB slots\n",tested,selectors);
}

